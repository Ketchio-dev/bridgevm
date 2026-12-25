//! A child process that is always reaped: a stop asks with TERM, then kills.
use std::io;
use std::process::{Child, ExitStatus};
use std::time::{Duration, Instant};

const POLL: Duration = Duration::from_millis(10);
/// From TERM to KILL. The VMM answers TERM by stopping its vCPUs and saving the UEFI vars and every NVMe
/// namespace (write-back ends with F_FULLFSYNC). 8 s leaves room for a large write-back on a slow disk and
/// still fits the app's 12 s wait for the end of a stop.
const GRACE: Duration = Duration::from_secs(8);

pub(crate) struct OwnedChild {
    pub(crate) child: Child,
}

impl OwnedChild {
    pub(crate) fn helper(child: Child) -> Self {
        Self { child }
    }

    /// Waits for the child to end; the flag says it was stopped because `cancelled` was true.
    pub(crate) fn wait(&mut self, cancelled: &dyn Fn() -> bool) -> io::Result<(ExitStatus, bool)> {
        loop {
            if let Some(status) = self.child.try_wait()? {
                return Ok((status, false));
            }
            if cancelled() {
                return Ok((self.stop()?, true));
            }
            std::thread::sleep(POLL);
        }
    }

    pub(crate) fn stop(&mut self) -> io::Result<ExitStatus> {
        if let Some(status) = self.child.try_wait()? {
            return Ok(status);
        }
        // SAFETY: the child is not reaped yet, so its PID is still its own.
        unsafe { libc::kill(self.child.id() as libc::pid_t, libc::SIGTERM) };
        let kill_at = Instant::now() + GRACE;
        loop {
            if let Some(status) = self.child.try_wait()? {
                return Ok(status);
            }
            if Instant::now() >= kill_at {
                self.child.kill()?;
                return self.child.wait();
            }
            std::thread::sleep(POLL);
        }
    }
}

impl Drop for OwnedChild {
    fn drop(&mut self) {
        let _ = self.stop();
    }
}

#[cfg(test)]
#[path = "owned_child_tests.rs"]
mod tests;
