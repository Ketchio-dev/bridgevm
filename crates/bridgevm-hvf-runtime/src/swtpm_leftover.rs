//! BridgeVM 0.1 ran the TPM in a program, swtpm. One whose runner was killed never stopped: launchd
//! adopted it, and it keeps the lock on the VM's TPM state, so after an update Windows could not start
//! until the Mac restarted. Before a run, a holder of that lock is stopped when it is an orphan (its
//! parent is launchd) whose executable is swtpm. Delete this once nobody updates from 0.1 any more: a
//! Mac restart also ends such a program.
use std::ffi::OsStr;
use std::fs::File;
use std::os::fd::AsRawFd;
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::time::{Duration, Instant};

/// swtpm's lock file in its state directory (SWTPM_NVRAM_Lock_Dir), a POSIX record lock.
const LOCK_FILE: &str = ".lock";
const GRACE: Duration = Duration::from_secs(2);

pub(crate) fn stop_orphaned_holder(state_dir: &Path) {
    let Some(pid) = lock_holder(state_dir) else {
        return;
    };
    if !orphaned_swtpm(pid) {
        return;
    }
    crate::report(format_args!(
        "vTPM: stopping swtpm {pid}, left running by an earlier run of this VM"
    ));
    for signal in [libc::SIGTERM, libc::SIGKILL] {
        // SAFETY: kill has no pointer arguments.
        unsafe { libc::kill(pid, signal) };
        let deadline = Instant::now() + GRACE;
        while lock_holder(state_dir) == Some(pid) {
            if Instant::now() >= deadline {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        if lock_holder(state_dir) != Some(pid) {
            return;
        }
    }
}

/// The process holding a write lock on the state's lock file, if any.
fn lock_holder(state_dir: &Path) -> Option<libc::pid_t> {
    let file = File::open(state_dir.join(LOCK_FILE)).ok()?;
    // SAFETY: flock is plain data; zero is a valid whole-file query (start 0, length 0).
    let mut lock: libc::flock = unsafe { std::mem::zeroed() };
    lock.l_type = libc::F_WRLCK as libc::c_short;
    lock.l_whence = libc::SEEK_SET as libc::c_short;
    // SAFETY: the fd is open for the call and `lock` outlives it.
    if unsafe { libc::fcntl(file.as_raw_fd(), libc::F_GETLK, &mut lock) } != 0 {
        return None;
    }
    (lock.l_type != libc::F_UNLCK as libc::c_short && lock.l_pid > 0).then_some(lock.l_pid)
}

fn orphaned_swtpm(pid: libc::pid_t) -> bool {
    // SAFETY: proc_bsdinfo is plain data, and proc_pidinfo writes at most `size` bytes into it.
    let mut info: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
    let size = std::mem::size_of::<libc::proc_bsdinfo>() as libc::c_int;
    let read = unsafe {
        libc::proc_pidinfo(
            pid,
            libc::PROC_PIDTBSDINFO,
            0,
            (&mut info as *mut libc::proc_bsdinfo).cast(),
            size,
        )
    };
    if read != size || info.pbi_ppid != 1 {
        return false;
    }
    let mut path = [0u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
    // SAFETY: proc_pidpath writes at most `path.len()` bytes.
    let length = unsafe { libc::proc_pidpath(pid, path.as_mut_ptr().cast(), path.len() as u32) };
    length > 0
        && Path::new(OsStr::from_bytes(&path[..length as usize])).file_name()
            == Some(OsStr::new("swtpm"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_support::Fixture;
    use std::process::Command;

    const DIR: &str = "BV_TEST_LOCK_DIR";

    /// Not a test of its own: what the copy of this program named swtpm runs.
    #[test]
    fn hold_the_lock() {
        let Some(dir) = std::env::var_os(DIR) else {
            return;
        };
        let file = File::create(Path::new(&dir).join(LOCK_FILE)).unwrap();
        // SAFETY: as in lock_holder.
        let mut lock: libc::flock = unsafe { std::mem::zeroed() };
        lock.l_type = libc::F_WRLCK as libc::c_short;
        let locked = unsafe { libc::fcntl(file.as_raw_fd(), libc::F_SETLK, &lock) };
        assert_eq!(locked, 0);
        std::thread::sleep(Duration::from_secs(20));
    }

    /// Starts `name` holding the lock; launchd adopts it once `sh` has ended.
    fn orphan(fixture: &Fixture, name: &str) -> libc::pid_t {
        let program = fixture.root.join(name);
        std::fs::copy(std::env::current_exe().unwrap(), &program).unwrap();
        let script = "\"$0\" --exact swtpm_leftover::tests::hold_the_lock >/dev/null 2>&1 &";
        let shell = Command::new("/bin/sh")
            .args(["-c", script])
            .arg(&program)
            .env(DIR, &fixture.root)
            .status();
        assert!(shell.unwrap().success());
        let deadline = Instant::now() + Duration::from_secs(10);
        loop {
            if let Some(pid) = lock_holder(&fixture.root) {
                return pid;
            }
            assert!(Instant::now() < deadline, "{name} did not take the lock");
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    #[test]
    fn only_an_orphaned_swtpm_is_stopped() {
        let fixture = Fixture::new();
        orphan(&fixture, "swtpm");
        stop_orphaned_holder(&fixture.root);
        assert_eq!(lock_holder(&fixture.root), None);

        let other = orphan(&fixture, "other");
        stop_orphaned_holder(&fixture.root);
        assert_eq!(lock_holder(&fixture.root), Some(other));
        // SAFETY: this test's own process.
        unsafe { libc::kill(other, libc::SIGKILL) };
    }
}
