//! Finds the installed app and checks that its CLI is one this command can drive.
//! The protocol marker is not a signature or a cryptographic trust check.

use crate::*;
use std::ffi::{CStr, OsStr};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::OpenOptionsExt;

const PROTOCOL_MARKER: &[u8] = b"bridgevm-native-cli-v1";
const MAX_EXECUTABLE_BYTES: u64 = 256 * 1024 * 1024;

#[derive(Debug, PartialEq, Eq)]
pub(super) struct Candidate {
    pub(super) path: PathBuf,
    pub(super) status: &'static str,
    pub(super) detail: Option<String>,
}

pub(super) fn installed_candidates() -> Result<Vec<PathBuf>> {
    let executable = env::current_exe()
        .and_then(|path| path.canonicalize())
        .context("could not locate the current bridgevm executable")?;
    Ok(candidates(&executable, account_home().as_deref()))
}

/// The first app that is there decides: an old one is never skipped for a later copy.
pub(super) fn resolve() -> Result<PathBuf> {
    resolve_candidates(installed_candidates()?)
}

fn resolve_candidates(paths: Vec<PathBuf>) -> Result<PathBuf> {
    let Some(first) = paths
        .into_iter()
        .map(inspect)
        .find(|candidate| candidate.status != "missing")
    else {
        bail!("compatible BridgeVM.app or BridgeVMControl.app was not found; install it in /Applications or ~/Applications, or use the CLI bundled in its Contents/Resources/target/release directory")
    };
    if let Some(problem) = first.detail {
        bail!(
            "incompatible native app at {}; install a current BridgeVM app or use its paired CLI: {problem}",
            first.path.display()
        );
    }
    Ok(first.path)
}

pub(super) fn inspect(path: PathBuf) -> Candidate {
    let (status, detail) = match fs::symlink_metadata(&path) {
        Ok(metadata) if !metadata.file_type().is_file() => (
            "invalid",
            Some("native app executable is not a regular file".to_string()),
        ),
        Ok(_) => match validate_marker(&path) {
            Ok(()) => ("compatible", None),
            Err(error) => ("incompatible", Some(format!("{error:#}"))),
        },
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => ("missing", None),
        Err(error) => ("unreadable", Some(error.to_string())),
    };
    Candidate {
        path,
        status,
        detail,
    }
}

fn candidates(executable: &Path, home: Option<&Path>) -> Vec<PathBuf> {
    let mut paths = Vec::new();
    if let Some(contents) = executable.ancestors().nth(4) {
        if contents.file_name() == Some(OsStr::new("Contents"))
            && executable == contents.join("Resources/target/release/bridgevm")
            && contents.parent().and_then(Path::extension) == Some(OsStr::new("app"))
        {
            paths.push(contents.join("MacOS/BridgeVMControl"));
        }
    }
    let roots = std::iter::once(PathBuf::from("/Applications"))
        .chain(home.map(|home| home.join("Applications")));
    for root in roots {
        for name in ["BridgeVM.app", "BridgeVMControl.app"] {
            paths.push(root.join(name).join("Contents/MacOS/BridgeVMControl"));
        }
    }
    paths.dedup();
    paths
}

fn validate_marker(path: &Path) -> Result<()> {
    let mut file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NONBLOCK | libc::O_NOFOLLOW | libc::O_CLOEXEC)
        .open(path)?;
    let metadata = file.metadata()?;
    if !metadata.is_file() || metadata.permissions().mode() & 0o111 == 0 {
        bail!("native app target must be a regular executable file");
    }
    if metadata.len() > MAX_EXECUTABLE_BYTES {
        bail!("native app executable exceeds the 256 MiB compatibility-check limit");
    }
    let mut total = 0_u64;
    let mut window = Vec::new();
    let mut buffer = [0_u8; 64 * 1024];
    loop {
        let read = file.read(&mut buffer)?;
        if read == 0 {
            break;
        }
        total += read as u64;
        if total > MAX_EXECUTABLE_BYTES {
            bail!("native app executable grew beyond the compatibility-check limit");
        }
        window.extend_from_slice(&buffer[..read]);
        if window
            .windows(PROTOCOL_MARKER.len())
            .any(|bytes| bytes == PROTOCOL_MARKER)
        {
            return Ok(());
        }
        let keep = window.len().min(PROTOCOL_MARKER.len() - 1);
        window.drain(..window.len() - keep);
    }
    bail!("native CLI protocol bridgevm-native-cli-v1 is missing; this app will not be launched")
}

fn account_home() -> Option<PathBuf> {
    // Resolve the account home without treating HOME as a helper override.
    let mut buffer = vec![0_u8; 128 * 1024];
    let mut entry = std::mem::MaybeUninit::<libc::passwd>::uninit();
    let mut result = std::ptr::null_mut();
    // getpwuid_r writes into caller-owned storage; pointers remain valid here.
    let status = unsafe {
        libc::getpwuid_r(
            libc::geteuid(),
            entry.as_mut_ptr(),
            buffer.as_mut_ptr().cast(),
            buffer.len(),
            &mut result,
        )
    };
    if status != 0 || result.is_null() {
        return None;
    }
    // A successful non-null result initializes entry and its NUL-terminated directory.
    let directory = unsafe { (*result).pw_dir };
    if directory.is_null() {
        return None;
    }
    let home = unsafe { CStr::from_ptr(directory) };
    let path = PathBuf::from(OsStr::from_bytes(home.to_bytes()));
    path.is_absolute().then_some(path)
}

#[cfg(test)]
#[path = "resolver_tests.rs"]
mod tests;
