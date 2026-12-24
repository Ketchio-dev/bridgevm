//! The deadline of vCPU0's next follow-up wake, kept by kqueue.
//!
//! macOS may deliver an ordinary timer late to save power. Under a throttled
//! parent, such as a background agent, a 16 ms condition-variable wait ended up
//! to 128 ms late (measured, at any QoS class), long enough for a guest to
//! repeat a key whose release was waiting. NOTE_CRITICAL opts this one out.

use std::io::{Error, ErrorKind, Result};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::ptr::{null, null_mut};
use std::sync::Mutex;
use std::time::Instant;

/// vCPU0 asks and one thread waits, on the same deadline. A request either
/// finds a wake still to come, whose tick asks again, or sets a new one.
pub(super) struct FollowupTimer {
    queue: OwnedFd,
    due: Mutex<Option<Instant>>,
}

impl FollowupTimer {
    pub(super) fn new() -> Result<Self> {
        // SAFETY: no pointers; a descriptor returned is new and owned here.
        let queue = unsafe { libc::kqueue() };
        if queue < 0 {
            return Err(Error::last_os_error());
        }
        Ok(Self {
            queue: unsafe { OwnedFd::from_raw_fd(queue) },
            due: Mutex::new(None),
        })
    }

    /// Wake by `deadline`; an earlier one already set stands.
    pub(super) fn wake_by(&self, deadline: Instant) {
        let mut due = self.due.lock().expect("follow-up deadline");
        if due.is_some_and(|due| due <= deadline) {
            return;
        }
        let left = deadline.saturating_duration_since(Instant::now());
        // Adding the same timer again replaces its deadline.
        let timer = libc::kevent {
            ident: 1,
            filter: libc::EVFILT_TIMER,
            flags: libc::EV_ADD | libc::EV_ONESHOT,
            fflags: libc::NOTE_NSECONDS | libc::NOTE_CRITICAL,
            data: left.as_nanos().max(1) as isize,
            udata: null_mut(),
        };
        // SAFETY: `timer` outlives the call, which writes no events.
        let added =
            unsafe { libc::kevent(self.queue.as_raw_fd(), &timer, 1, null_mut(), 0, null()) };
        if added == 0 {
            *due = Some(deadline);
        }
    }

    /// Returns once the deadline has passed, and clears it.
    pub(super) fn wait(&self) {
        let mut event = std::mem::MaybeUninit::uninit();
        // SAFETY: `event` has room for the one event asked for; it is not read.
        while unsafe {
            libc::kevent(self.queue.as_raw_fd(), null(), 0, event.as_mut_ptr(), 1, null())
        } < 0
        {
            let error = Error::last_os_error();
            assert_eq!(error.kind(), ErrorKind::Interrupted, "follow-up timer: {error}");
        }
        *self.due.lock().expect("follow-up deadline") = None;
    }
}
