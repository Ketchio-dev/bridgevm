//! Suspend and resume of the TIS frontend, of swtpm's control-channel bytes,
//! and of a real swtpm when one is installed.

use super::*;
use std::io::{Read, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicU32, Ordering};
use std::thread::JoinHandle;
use std::time::Duration;

const LOC1: u64 = LOCALITY_SIZE;
const STARTUP_CLEAR: [u8; 12] = [0x80, 0x01, 0, 0, 0, 12, 0, 0, 0x01, 0x44, 0, 0];
/// TPM2_PCR_Read of SHA-256 PCR 16; the digest is the response's last 32 bytes.
const READ_PCR16: [u8; 20] = [
    0x80, 0x01, 0, 0, 0, 20, 0, 0, 0x01, 0x7e, 0, 0, 0, 1, 0, 0x0b, 3, 0, 0, 1,
];

/// Answers every command with a success that carries the command back.
#[derive(Debug)]
struct Echo;

impl Tpm2Backend for Echo {
    fn execute(&mut self, _: u8, command: &[u8]) -> Result<Vec<u8>, TpmBackendError> {
        let mut response = vec![0x80, 0x01, 0, 0, 0, 10 + command.len() as u8, 0, 0, 0, 0];
        response.extend_from_slice(command);
        Ok(response)
    }
}

fn send(tis: &mut TpmTis, base: u64, command: &[u8]) {
    tis.mmio_write(base + REG_STS, 1, STS_COMMAND_READY as u64);
    for &byte in command {
        tis.mmio_write(base + REG_DATA_FIFO, 1, u64::from(byte));
    }
    tis.mmio_write(base + REG_STS, 1, STS_TPM_GO as u64);
}

fn receive(tis: &mut TpmTis, base: u64) -> Vec<u8> {
    let mut response = Vec::new();
    while tis.mmio_read(base + REG_STS, 1) as u8 & STS_DATA_AVAILABLE != 0 {
        response.push(tis.mmio_read(base + REG_DATA_FIFO, 1) as u8);
    }
    response
}

fn registers(tis: &mut TpmTis) -> Vec<u64> {
    (0..LOCALITY_COUNT as u64)
        .flat_map(|locality| {
            [REG_ACCESS, REG_STS, REG_INT_ENABLE, REG_INT_STATUS]
                .map(|register| locality * LOCALITY_SIZE + register)
        })
        .map(|offset| tis.mmio_read(offset, 4))
        .collect()
}

fn restored(tis: &TpmTis, backend: Box<dyn Tpm2Backend>) -> TpmTis {
    let mut fresh = TpmTis::new(backend);
    fresh.restore_state(&tis.snapshot_state());
    fresh
}

#[test]
fn a_restored_tis_continues_a_half_read_response_and_a_half_written_command() {
    let mut tis = TpmTis::new(Box::new(Echo));
    tis.mmio_write(LOC1 + REG_ACCESS, 1, ACCESS_REQUEST_USE as u64);
    tis.mmio_write(3 * LOCALITY_SIZE + REG_ACCESS, 1, ACCESS_REQUEST_USE as u64);
    tis.mmio_write(LOC1 + REG_INT_ENABLE, 4, 0x8000_0005);
    send(&mut tis, LOC1, &STARTUP_CLEAR);
    let first = tis.mmio_read(LOC1 + REG_DATA_FIFO, 4);
    assert_eq!(first, 0x0000_0180);

    let mut resumed = restored(&tis, Box::new(Echo));
    assert_eq!(registers(&mut resumed), registers(&mut tis));
    let rest = receive(&mut resumed, LOC1);
    assert_eq!(rest.len(), 10 + STARTUP_CLEAR.len() - 4);
    assert_eq!(rest, receive(&mut tis, LOC1));
    // A response retry rewinds to the start of the same response.
    resumed.mmio_write(LOC1 + REG_STS, 1, STS_RESPONSE_RETRY as u64);
    assert_eq!(resumed.mmio_read(LOC1 + REG_DATA_FIFO, 4), first);

    // Suspend again in the middle of writing the next command.
    resumed.mmio_write(LOC1 + REG_STS, 1, STS_COMMAND_READY as u64);
    for &byte in &READ_PCR16[..7] {
        resumed.mmio_write(LOC1 + REG_DATA_FIFO, 1, u64::from(byte));
    }
    let mut again = restored(&resumed, Box::new(Echo));
    assert_eq!(registers(&mut again), registers(&mut resumed));
    assert_ne!(again.mmio_read(LOC1 + REG_STS, 1) as u8 & STS_EXPECT, 0);
    for &byte in &READ_PCR16[7..] {
        again.mmio_write(LOC1 + REG_DATA_FIFO, 1, u64::from(byte));
    }
    again.mmio_write(LOC1 + REG_STS, 1, STS_TPM_GO as u64);
    assert_eq!(receive(&mut again, LOC1)[10..], READ_PCR16);
}

#[test]
fn a_backend_without_support_refuses_to_save_volatile_state() {
    TpmTis::new(Box::new(Echo))
        .save_volatile()
        .expect_err("the default backend method reports it is unsupported");
}

/// A short private directory, so that socket paths fit sockaddr_un.
struct TempDir(PathBuf);

impl TempDir {
    fn new() -> Self {
        static NEXT: AtomicU32 = AtomicU32::new(0);
        let n = NEXT.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!("bvs-{}-{n}", std::process::id()));
        std::fs::create_dir(&dir).unwrap();
        Self(dir)
    }

    fn data(&self) -> PathBuf {
        self.0.join("d")
    }

    fn control(&self) -> PathBuf {
        self.0.join("c")
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn with_timeouts(stream: UnixStream) -> UnixStream {
    let timeout = Some(Duration::from_secs(10));
    stream.set_read_timeout(timeout).unwrap();
    stream.set_write_timeout(timeout).unwrap();
    stream
}

/// Play swtpm's control socket: for each `(request, result)` in turn, expect
/// exactly those bytes and answer with the result, then expect the close.
fn serve_control(path: &Path, script: Vec<(Vec<u8>, u32)>) -> JoinHandle<()> {
    let listener = UnixListener::bind(path).unwrap();
    std::thread::spawn(move || {
        let mut control = with_timeouts(listener.accept().unwrap().0);
        for (expected, result) in script {
            let mut request = vec![0; expected.len()];
            control.read_exact(&mut request).unwrap();
            assert_eq!(request, expected);
            control.write_all(&result.to_be_bytes()).unwrap();
        }
        assert_eq!(control.read(&mut [0]).unwrap(), 0, "no further request");
    })
}

const INIT_KEEP: [u8; 8] = [0, 0, 0, 2, 0, 0, 0, 0];
const INIT_DELETE_VOLATILE: [u8; 8] = [0, 0, 0, 2, 0, 0, 0, 1];
const STORE_VOLATILE: [u8; 4] = [0, 0, 0, 0x0a];

#[test]
fn resume_and_save_send_the_documented_control_bytes() {
    let dir = TempDir::new();
    let _data = UnixListener::bind(dir.data()).unwrap();
    let control = serve_control(
        &dir.control(),
        vec![
            (INIT_KEEP.to_vec(), 0),
            (INIT_DELETE_VOLATILE.to_vec(), 0),
            (STORE_VOLATILE.to_vec(), 9),
            (STORE_VOLATILE.to_vec(), 0),
            (INIT_DELETE_VOLATILE.to_vec(), 0),
            (INIT_KEEP.to_vec(), 0),
        ],
    );
    let mut backend =
        SwtpmUnixBackend::connect_for_resume(dir.data(), Some(dir.control())).unwrap();
    backend.drop_saved_volatile().unwrap();
    // A refused save is reported but leaves the backend usable.
    let refused = backend.save_volatile().unwrap_err().to_string();
    assert!(refused.contains("CMD_STORE_VOLATILE returned control result 0x00000009"));
    backend.save_volatile().unwrap();
    backend.reset().unwrap();
    drop(backend);
    control.join().unwrap();
}

#[test]
fn saving_needs_a_control_socket_and_a_lost_reply_latches_the_backend() {
    let (data, _data_peer) = UnixStream::pair().unwrap();
    SwtpmUnixBackend::from_streams(with_timeouts(data), None)
        .save_volatile()
        .expect_err("there is no control socket");

    let (data, _data_peer) = UnixStream::pair().unwrap();
    let (control, control_peer) = UnixStream::pair().unwrap();
    let mut backend =
        SwtpmUnixBackend::from_streams(with_timeouts(data), Some(with_timeouts(control)));
    drop(control_peer);
    backend.save_volatile().expect_err("swtpm is gone");
    let later = backend.reset().unwrap_err().to_string();
    assert!(later.contains("failed closed earlier"), "{later}");
}

/// A real swtpm with the product's flags and an encrypted state directory.
struct Swtpm(Child);

impl Swtpm {
    fn start(dir: &TempDir) -> Self {
        let _ = std::fs::remove_file(dir.data());
        let _ = std::fs::remove_file(dir.control());
        let mut child = Command::new("swtpm")
            .args(["socket", "--tpm2", "--tpmstate"])
            .arg(format!("dir={}", dir.0.display()))
            .arg("--server")
            .arg(format!("type=unixio,path={}", dir.data().display()))
            .arg("--ctrl")
            .arg(format!("type=unixio,path={}", dir.control().display()))
            .args(["--flags", "not-need-init,startup-clear"])
            .args(["--key", "fd=0,format=binary,mode=aes-256-cbc"])
            .stdin(Stdio::piped())
            .spawn()
            .unwrap();
        child.stdin.take().unwrap().write_all(&[7; 32]).unwrap();
        let swtpm = Self(child);
        for _ in 0..200 {
            if dir.data().exists() && dir.control().exists() {
                return swtpm;
            }
            std::thread::sleep(Duration::from_millis(25));
        }
        panic!("swtpm did not create its sockets");
    }

    /// SIGTERM until it ends, as the supervisor stops it: swtpm can forget one that arrives while it
    /// handles the connection just closed (owned_child_wait.rs).
    fn terminate(mut self) {
        for _ in 0..40 {
            // SAFETY: the child is ours and not reaped yet; kill has no pointer arguments.
            unsafe { libc::kill(self.0.id() as libc::pid_t, libc::SIGTERM) };
            for _ in 0..10 {
                if let Some(status) = self.0.try_wait().unwrap() {
                    assert!(status.success());
                    return;
                }
                std::thread::sleep(Duration::from_millis(25));
            }
        }
        panic!("swtpm did not end");
    }
}

impl Drop for Swtpm {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

/// swtpm's socket paths appear a moment before it listens on them.
fn connected(connect: impl Fn() -> Result<SwtpmUnixBackend, TpmBackendError>) -> SwtpmUnixBackend {
    for _ in 0..200 {
        match connect() {
            Err(TpmBackendError::Io(error))
                if error.kind() == std::io::ErrorKind::ConnectionRefused =>
            {
                std::thread::sleep(Duration::from_millis(25));
            }
            result => return result.unwrap(),
        }
    }
    panic!("swtpm did not listen");
}

fn run(tis: &mut TpmTis, command: &[u8]) -> Vec<u8> {
    send(tis, 0, command);
    let response = receive(tis, 0);
    assert_eq!(packet_code(&response), Some(0), "{response:02x?}");
    response
}

fn pcr16(tis: &mut TpmTis) -> Vec<u8> {
    let response = run(tis, &READ_PCR16);
    response[response.len() - 32..].to_vec()
}

/// TPM2_PCR_Extend of SHA-256 PCR 16 with an empty password authorization.
fn extend_pcr16(tis: &mut TpmTis) {
    let mut command = vec![0x80, 0x02, 0, 0, 0, 65, 0, 0, 0x01, 0x82, 0, 0, 0, 16];
    command.extend_from_slice(&[0, 0, 0, 9, 0x40, 0, 0, 9, 0, 0, 0, 0, 0]);
    command.extend_from_slice(&[0, 0, 0, 1, 0, 0x0b]);
    command.extend_from_slice(&[0x5a; 32]);
    run(tis, &command);
}

#[test]
fn a_real_swtpm_keeps_its_pcrs_across_a_suspend_but_not_across_a_reset() {
    if Command::new("swtpm").arg("--version").output().is_err() {
        eprintln!("skipped: swtpm is not installed");
        return;
    }
    let dir = TempDir::new();
    let volatile = dir.0.join("tpm2-00.volatilestate");

    let swtpm = Swtpm::start(&dir);
    let backend = connected(|| SwtpmUnixBackend::connect_for_boot(dir.data(), Some(dir.control())));
    let mut tis = TpmTis::new(Box::new(backend));
    tis.mmio_write(REG_ACCESS, 1, ACCESS_REQUEST_USE as u64);
    run(&mut tis, &STARTUP_CLEAR);
    assert_eq!(pcr16(&mut tis), [0; 32]);
    extend_pcr16(&mut tis);
    let extended = pcr16(&mut tis);
    assert_ne!(extended, [0; 32]);

    // Suspend with a PCR read answered but not yet fetched by the guest.
    send(&mut tis, 0, &READ_PCR16);
    let state = tis.snapshot_state();
    tis.save_volatile().unwrap();
    drop(tis);
    swtpm.terminate();
    assert!(volatile.exists());

    let swtpm = Swtpm::start(&dir);
    let backend =
        connected(|| SwtpmUnixBackend::connect_for_resume(dir.data(), Some(dir.control())));
    let mut tis = TpmTis::new(Box::new(backend));
    tis.restore_state(&state);
    assert!(
        volatile.exists(),
        "a resume that is given up can be tried again"
    );
    tis.drop_saved_volatile().unwrap();
    assert!(!volatile.exists(), "the resume consumes the saved state");
    assert!(receive(&mut tis, 0).ends_with(&extended));
    assert_eq!(pcr16(&mut tis), extended);

    // A guest reset after the resume is an ordinary power cycle.
    tis.reset().unwrap();
    tis.mmio_write(REG_ACCESS, 1, ACCESS_REQUEST_USE as u64);
    run(&mut tis, &STARTUP_CLEAR);
    assert_eq!(pcr16(&mut tis), [0; 32]);

    // Save again; the TPM keeps working if the guest runs on. Then boot
    // without that suspend.
    extend_pcr16(&mut tis);
    tis.save_volatile().unwrap();
    let saved = pcr16(&mut tis);
    extend_pcr16(&mut tis);
    assert_ne!(pcr16(&mut tis), saved);
    drop(tis);
    swtpm.terminate();
    let swtpm = Swtpm::start(&dir);
    let backend = connected(|| SwtpmUnixBackend::connect_for_boot(dir.data(), Some(dir.control())));
    let mut tis = TpmTis::new(Box::new(backend));
    tis.mmio_write(REG_ACCESS, 1, ACCESS_REQUEST_USE as u64);
    run(&mut tis, &STARTUP_CLEAR);
    assert_eq!(pcr16(&mut tis), [0; 32]);
    drop(tis);
    swtpm.terminate();
}
