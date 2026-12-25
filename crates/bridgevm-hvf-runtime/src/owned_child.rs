//! A child process that is always reaped: a stop asks with TERM, then kills.
use std::io;
use std::process::{Child, ExitStatus};
use std::time::{Duration, Instant};

const POLL: Duration = Duration::from_millis(10);

pub(crate) struct OwnedChild {
    pub(crate) child: Child,
    /// How long the child gets between the first TERM and KILL.
    grace: Duration,
    /// How often TERM is sent.
    term_every: Duration,
}

impl OwnedChild {
    /// The VMM answers TERM by stopping its vCPUs and saving the UEFI vars and every NVMe namespace
    /// (write-back ends with F_FULLFSYNC). 8 s leaves room for a large write-back on a slow disk and
    /// still fits the app's 12 s wait for the end of a stop.
    pub(crate) fn helper(child: Child) -> Self {
        let grace = Duration::from_secs(8);
        Self {
            child,
            grace,
            term_every: grace,
        }
    }

    /// swtpm ends at once on TERM, unless the TERM came while it handled the helper's closed
    /// connection: swtpm 0.10.1 then overwrites its stop flag and polls without end. Another TERM
    /// sets it again, and swtpm shuts the TPM down before it exits.
    pub(crate) fn swtpm(child: Child) -> Self {
        Self {
            child,
            grace: Duration::from_secs(2),
            term_every: Duration::from_millis(250),
        }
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
        let kill_at = Instant::now() + self.grace;
        let mut term_at = Instant::now();
        loop {
            if let Some(status) = self.child.try_wait()? {
                return Ok(status);
            }
            let now = Instant::now();
            if now >= kill_at {
                self.child.kill()?;
                return self.child.wait();
            }
            if now >= term_at {
                term_at = now + self.term_every;
                // SAFETY: the child is not reaped yet, so its PID is still its own.
                unsafe { libc::kill(self.child.id() as libc::pid_t, libc::SIGTERM) };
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
