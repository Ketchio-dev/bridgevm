//! The run's swtpm.
//!
//! One swtpm serves every helper generation of a run -- TPM state must
//! survive a guest reset exactly like the disk does -- so it starts before
//! the first generation and stops when the run ends.

use crate::owned_child::OwnedChild;
use crate::RuntimeError;
use std::io::{Error, Read, Write};
use std::os::unix::fs::DirBuilderExt;
use std::os::unix::net::{SocketAddr, UnixStream};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

#[path = "vtpm_leftover.rs"]
mod leftover;

pub struct VtpmConfig {
    pub state_dir: PathBuf,
    pub swtpm_bin: PathBuf,
    /// The raw AES-256 key of the encrypted vTPM state. swtpm reads it from its
    /// fd 0 -- never argv, never env, never a file.
    pub state_key: [u8; 32],
}

/// A running swtpm bound to two Unix sockets. Dropping it stops the process
/// and removes the runtime directory.
pub struct SwtpmProcess {
    child: OwnedChild,
    pub data_socket: PathBuf,
    pub control_socket: PathBuf,
}

impl Drop for SwtpmProcess {
    fn drop(&mut self) {
        let _ = self.child.stop();
        if let Some(directory) = self.data_socket.parent() {
            let _ = std::fs::remove_dir_all(directory);
        }
    }
}

/// Starts swtpm and waits until both sockets exist. The socket directory is
/// fresh and private (0700); the state directory is created if missing.
pub fn start_swtpm(
    config: &VtpmConfig,
    cancelled: &dyn Fn() -> bool,
) -> Result<SwtpmProcess, RuntimeError> {
    let io = |context| move |source| RuntimeError::Io { context, source };
    std::fs::create_dir_all(&config.state_dir).map_err(io("create vTPM state dir"))?;
    leftover::stop_orphaned_holder(&config.state_dir);
    let name = unique_runtime_dir_name();
    // A long TMPDIR would not leave room for the socket names in sockaddr_un.
    let mut directory = std::env::temp_dir().join(&name);
    if SocketAddr::from_pathname(directory.join("control.sock")).is_err() {
        directory = Path::new("/tmp").join(name);
    }
    std::fs::DirBuilder::new()
        .mode(0o700)
        .create(&directory)
        .map_err(io("create swtpm runtime dir"))?;
    let data_socket = directory.join("data.sock");
    let control_socket = directory.join("control.sock");
    let socket = |path: &Path| format!("type=unixio,path={},mode=0600", path.display());
    let child = Command::new(&config.swtpm_bin)
        .args(["socket", "--tpm2", "--tpmstate"])
        .arg(format!("dir={}", config.state_dir.display()))
        .args(["--server", &socket(&data_socket)])
        .args(["--ctrl", &socket(&control_socket)])
        .args(["--flags", "not-need-init,startup-clear"])
        .args(["--key", "fd=0,format=binary,mode=aes-256-cbc"])
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|source| {
            let _ = std::fs::remove_dir(&directory);
            io("spawn swtpm")(source)
        })?;
    let mut process = SwtpmProcess {
        child: OwnedChild::swtpm(child),
        data_socket,
        control_socket,
    };
    let child = &mut process.child.child;
    if let Some(mut stdin) = child.stdin.take() {
        stdin
            .write_all(&config.state_key)
            .map_err(io("deliver swtpm state key"))?;
    }
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        if let Some(status) = child.try_wait().map_err(io("observe swtpm startup"))? {
            let status = Error::other(status.to_string());
            return Err(io("swtpm exited before creating its sockets")(status));
        }
        if process.data_socket.exists() && answers(&process.control_socket) {
            return Ok(process);
        }
        if cancelled() || Instant::now() >= deadline {
            return Err(io("swtpm socket wait")(Error::other(
                "cancelled or timed out",
            )));
        }
        std::thread::sleep(Duration::from_millis(10));
    }
}

/// swtpm binds its sockets before it opens the state, so with a wrong key they exist for a moment:
/// it is up once it answers the control socket (CMD_GET_CAPABILITY).
fn answers(control: &Path) -> bool {
    let ask = || {
        let mut stream = UnixStream::connect(control)?;
        stream.set_read_timeout(Some(Duration::from_secs(5)))?;
        stream.write_all(&1u32.to_be_bytes())?;
        stream.read_exact(&mut [0; 8])
    };
    ask().is_ok()
}

/// Unique in this process, and short: a socket path is capped at 104 bytes.
fn unique_runtime_dir_name() -> String {
    static NEXT: AtomicU64 = AtomicU64::new(0);
    format!(
        "bridgevm-vtpm-{}-{}",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    )
}

#[cfg(test)]
#[path = "vtpm_tests.rs"]
mod tests;
