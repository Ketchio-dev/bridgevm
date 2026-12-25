//! What the app wants of the run. It holds the runner's stdin open: any byte there is a stop, and
//! the end of the stream means the app crashed or was force-quit.
//!
//! Then the runner lets Windows shut itself down first, as the app's Stop does without the guest
//! agent: it presses the guest's ACPI power button through `input.ctl` (after a RESUME, since a
//! paused guest could not take the press), waits up to the app's quit deadline, and only then
//! cancels the run (helper SIGTERM: vars and disk written back, ending with F_FULLFSYNC). A TERM or
//! INT to the runner cancels it at once.
use std::cell::Cell;
use std::fs::OpenOptions;
use std::io::{Read, Write};
use std::os::fd::AsRawFd;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

/// The app's quit waits as long for Windows (`ControlAppTermination.deadline`).
const BUDGET: Duration = Duration::from_secs(60);

static STOPPED: AtomicBool = AtomicBool::new(false);
static GONE: AtomicBool = AtomicBool::new(false);

extern "C" fn stop(_: libc::c_int) {
    STOPPED.store(true, Ordering::Relaxed);
}

pub(crate) fn watch(mut input: impl Read + Send + 'static) {
    for signal in [libc::SIGTERM, libc::SIGINT] {
        // SAFETY: the handler only stores to an atomic.
        unsafe { libc::signal(signal, stop as *const () as usize) };
    }
    std::thread::spawn(move || {
        let stopped = matches!(input.read(&mut [0]), Ok(1..));
        let wish = if stopped { &STOPPED } else { &GONE };
        wish.store(true, Ordering::Relaxed);
    });
}

pub(crate) struct Owner {
    input_control: PathBuf,
    /// A helper, so a guest, is running.
    pub(crate) helper_running: Cell<bool>,
    pressed_at: Cell<Option<Instant>>,
}

impl Owner {
    pub(crate) fn new(input_control: PathBuf) -> Self {
        Self {
            input_control,
            helper_running: Cell::new(false),
            pressed_at: Cell::new(None),
        }
    }

    pub(crate) fn cancels(&self) -> bool {
        STOPPED.load(Ordering::Relaxed)
            || GONE.load(Ordering::Relaxed) && self.gone_too_long(Instant::now())
    }

    fn gone_too_long(&self, now: Instant) -> bool {
        // The guest turned off, or restarted, by itself.
        if !self.helper_running.get() {
            return true;
        }
        if let Some(at) = self.pressed_at.get() {
            return now.duration_since(at) >= BUDGET;
        }
        // The app creates the file; without it there is no press.
        let pressed = OpenOptions::new()
            .append(true)
            .open(&self.input_control)
            .and_then(|mut file| {
                // The helper compacts the file under this lock.
                // SAFETY: flock on an open descriptor; closing it releases the lock.
                unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX) };
                file.write_all(b"RESUME\nPOWERBUTTON\n")
            });
        self.pressed_at.set(Some(now));
        bridgevm_hvf_runtime::report(format_args!(
            "the app is gone; pressed the guest's power button: {pressed:?}"
        ));
        pressed.is_err()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn without_the_app_windows_gets_a_minute_to_shut_down() {
        let input = std::env::temp_dir().join(format!("bv-owner-{}.ctl", std::process::id()));
        let start = Instant::now();
        let owner = Owner::new(input.clone());
        assert!(
            owner.gone_too_long(start),
            "no guest yet: nothing may start"
        );
        owner.helper_running.set(true);
        assert!(owner.gone_too_long(start), "no input file, no press");
        assert!(!input.exists());

        std::fs::write(&input, "KEY a\n").unwrap();
        let owner = Owner::new(input.clone());
        owner.helper_running.set(true);
        assert!(!owner.gone_too_long(start));
        assert!(!owner.gone_too_long(start + BUDGET / 2));
        let text = std::fs::read_to_string(&input).unwrap();
        assert_eq!(text, "KEY a\nRESUME\nPOWERBUTTON\n", "one press");
        assert!(owner.gone_too_long(start + BUDGET));
        owner.helper_running.set(false);
        assert!(owner.gone_too_long(start), "the guest turned off");
        std::fs::remove_file(&input).unwrap();
    }
}
