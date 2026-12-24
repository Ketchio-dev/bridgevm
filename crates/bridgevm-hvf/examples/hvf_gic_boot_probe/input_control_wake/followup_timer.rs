//! The deadline of vCPU0's next follow-up wake, kept by kqueue. The HDA service
//! tick paces itself with one too.
//!
//! macOS may deliver an ordinary timer late to save power. Under a throttled
//! parent, such as a background agent, a 16 ms condition-variable wait ended up
//! to 128 ms late (measured, at any QoS class), long enough for a guest to
//! repeat a key whose release was waiting. NOTE_CRITICAL opts this one out.

use std::io::{Error, ErrorKind, Result};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::ptr::{null, null_mut};
use std::sync::Mutex;
use std::time::{Duration, Instant};

/// vCPU0 asks and one thread waits, on the same deadline. A request either
/// finds a wake still to come, whose tick asks again, or sets a new one.
pub(crate) struct FollowupTimer {
    queue: OwnedFd,
    due: Mutex<Option<Instant>>,
}

impl FollowupTimer {
    pub(crate) fn new() -> Result<Self> {
        // SAFETY: no pointers; a descriptor returned is new and owned here.
        let queue = unsafe { libc::kqueue() };
        if queue < 0 {
            return Err(Error::last_os_error());
        }
        Ok(Self::on(unsafe { OwnedFd::from_raw_fd(queue) }))
    }

    fn on(queue: OwnedFd) -> Self {
        Self {
            queue,
            due: Mutex::new(None),
        }
    }

    /// Wake by `deadline`; an earlier one already set stands.
    pub(crate) fn wake_by(&self, deadline: Instant) {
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
    pub(crate) fn wait(&self) {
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

/// Give the calling thread realtime scheduling, which needs no privilege. On a
/// loaded Mac this thread was up to 56 ms late to run after its timer fired,
/// 51 ms with user-interactive QoS. For threads with little work per wake.
pub(crate) fn run_on_time() {
    let ticks = crate::frame_workgroup::MachTicks::new();
    let mut policy = libc::thread_time_constraint_policy_data_t {
        period: 0,
        computation: ticks.of(Duration::from_micros(500)) as u32,
        constraint: ticks.of(Duration::from_millis(1)) as u32,
        preemptible: 1,
    };
    // SAFETY: changes only the calling thread; `policy` has the size given.
    let status = unsafe {
        libc::thread_policy_set(
            libc::pthread_mach_thread_np(libc::pthread_self()),
            libc::THREAD_TIME_CONSTRAINT_POLICY as libc::thread_policy_flavor_t,
            std::ptr::from_mut(&mut policy).cast(),
            libc::THREAD_TIME_CONSTRAINT_POLICY_COUNT,
        )
    };
    if status != 0 {
        eprintln!("timer thread: realtime scheduling refused: {status}");
    }
}

#[cfg(test)]
impl FollowupTimer {
    /// The wake asked for, as if it had just come.
    pub(super) fn take_due(&self) -> Option<Instant> {
        self.due.lock().unwrap().take()
    }
}

/// Whether the kernel has a time constraint set for the calling thread.
#[cfg(test)]
pub(crate) fn on_realtime_thread() -> bool {
    let mut policy = [0u32; libc::THREAD_TIME_CONSTRAINT_POLICY_COUNT as usize];
    let (mut count, mut default) = (libc::THREAD_TIME_CONSTRAINT_POLICY_COUNT, 0);
    // SAFETY: reads the calling thread's policy into locals of the size given.
    let status = unsafe {
        libc::thread_policy_get(
            libc::pthread_mach_thread_np(libc::pthread_self()),
            libc::THREAD_TIME_CONSTRAINT_POLICY as libc::thread_policy_flavor_t,
            policy.as_mut_ptr().cast(),
            &mut count,
            &mut default,
        )
    };
    status == 0 && default == 0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_earliest_deadline_stands() {
        let timer = FollowupTimer::new().unwrap();
        let soon = Instant::now() + Duration::from_secs(600);
        timer.wake_by(soon + Duration::from_secs(60));
        timer.wake_by(soon);
        timer.wake_by(soon + Duration::from_micros(1));
        assert_eq!(timer.take_due(), Some(soon));
        assert_eq!(timer.take_due(), None);
    }

    #[test]
    fn a_deadline_that_could_not_be_set_is_not_promised() {
        // Not a kqueue, so every request fails.
        let timer = FollowupTimer::on(std::fs::File::open("/dev/null").unwrap().into());
        timer.wake_by(Instant::now());
        assert_eq!(timer.take_due(), None, "a later request must try again");
    }
}
