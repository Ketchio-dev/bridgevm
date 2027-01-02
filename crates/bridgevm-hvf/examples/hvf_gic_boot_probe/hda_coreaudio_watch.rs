//! When the output queue pauses, starts and is replaced, without any CoreAudio
//! call.
//!
//! - A running queue makes coreaudiod hold a PreventUserIdleSystemSleep assertion
//!   for this process, so a VM that played nothing kept the Mac awake. The queue
//!   pauses once the guest has written no PCM for between `IDLE_PAUSE` and twice
//!   that, and starts again at the next write.
//! - A new queue on the current default output replaces it when that output
//!   changed, a start failed, a callback could not hand its buffer back, or the
//!   queue should play and does not: it reports that it stopped, or its callbacks
//!   stopped for `STALL` although it reports running. A device may start late, so
//!   it is asked only `START_GRACE` after a start, and a queue without a callback
//!   since its start is left alone, so a silent device is not reopened in a loop.

use std::sync::atomic::{
    AtomicBool, AtomicI32, AtomicU64,
    Ordering::{Acquire, Relaxed, Release, SeqCst},
};
use std::sync::{Mutex, OnceLock, PoisonError};
use std::thread::Thread;
use std::time::{Duration, Instant};

pub(super) const IDLE_PAUSE: Duration = Duration::from_secs(1);
const START_GRACE: Duration = Duration::from_millis(500);
/// A playing queue calls back every 10 ms.
const STALL: Duration = Duration::from_secs(2);
/// Supervisor lines kept for the producer; the oldest go first, but never the
/// latest output status.
const MAX_NOTICES: usize = 8;
/// How hda_coreaudio_output.rs starts OUTPUT_MOVED and OUTPUT_NOT_OPEN. The app
/// shows the last one it read, and a failure that lasts is said only once.
const STATUS_PREFIX: &str = "HDA CoreAudio output: ";

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum Step {
    Pause,
    Start,
}

/// The supervisor's view of the queue.
pub(super) struct QueueWatch {
    writes: u64,
    quiet_since: Instant,
    /// `None` while paused.
    started_at: Option<Instant>,
}

impl QueueWatch {
    /// A queue started at `now`, with `writes` PCM writes seen so far.
    pub(super) fn new(writes: u64, now: Instant) -> Self {
        Self {
            writes,
            quiet_since: now,
            started_at: Some(now),
        }
    }

    pub(super) fn playing(&self) -> bool {
        self.started_at.is_some()
    }

    /// Whether to pause or start at `now`, given the sink's write count.
    pub(super) fn step(&mut self, writes: u64, now: Instant) -> Option<Step> {
        if writes != self.writes {
            self.writes = writes;
            self.quiet_since = now;
            if self.playing() {
                return None;
            }
            self.started_at = Some(now);
            return Some(Step::Start);
        }
        if !self.playing() || now.saturating_duration_since(self.quiet_since) < IDLE_PAUSE {
            return None;
        }
        self.started_at = None;
        Some(Step::Pause)
    }

    pub(super) fn note_replaced(&mut self, now: Instant) {
        if self.playing() {
            self.started_at = Some(now);
        }
    }

    /// How long the supervisor may sleep; `None` while paused, since the next write
    /// wakes it.
    pub(super) fn sleep(&self, now: Instant) -> Option<Duration> {
        self.playing()
            .then(|| (self.quiet_since + IDLE_PAUSE).saturating_duration_since(now))
    }

    /// Whether a queue that should play does not.
    pub(super) fn silent(
        &self,
        now: Instant,
        last_callback: Option<Instant>,
        is_running: impl FnOnce() -> bool,
    ) -> bool {
        let Some(started) = self.started_at else {
            return false;
        };
        let stalled = last_callback
            .is_some_and(|at| at > started && now.saturating_duration_since(at) >= STALL);
        stalled || (now.saturating_duration_since(started) >= START_GRACE && !is_running())
    }
}

/// What the producer, the callback, the default-output listener and the supervisor
/// tell each other. The producer adds one atomic and loads another per write; it
/// unparks the supervisor only while the queue is paused.
#[derive(Default)]
pub(super) struct OutputControl {
    writes: AtomicU64,
    paused: AtomicBool,
    stop: AtomicBool,
    default_output_changed: AtomicBool,
    enqueue_failed: AtomicI32,
    supervisor: OnceLock<Thread>,
    notices: Mutex<Vec<String>>,
    has_notices: AtomicBool,
}

impl OutputControl {
    /// The sink wrote PCM or wants what is buffered played. Producer only.
    pub(super) fn note_pcm(&self) {
        self.writes.fetch_add(1, SeqCst);
        // Paired with `set_paused`: either the supervisor's next read of the
        // write count sees this write, or this load sees the pause.
        if self.paused.load(SeqCst) {
            self.wake();
        }
    }

    pub(super) fn writes(&self) -> u64 {
        self.writes.load(SeqCst)
    }

    /// Set before the queue pauses and before the supervisor reads the write
    /// count again; cleared before the queue starts.
    pub(super) fn set_paused(&self, paused: bool) {
        self.paused.store(paused, SeqCst);
    }

    /// The supervisor names itself before its first pause, so a write that sees a
    /// pause always finds it.
    pub(super) fn register_supervisor(&self, thread: Thread) {
        let _ = self.supervisor.set(thread);
    }

    fn wake(&self) {
        if let Some(thread) = self.supervisor.get() {
            thread.unpark();
        }
    }

    /// Listener thread.
    pub(super) fn note_default_output_changed(&self) {
        self.default_output_changed.store(true, SeqCst);
        self.wake();
    }

    pub(super) fn take_default_output_changed(&self) -> bool {
        self.default_output_changed.swap(false, SeqCst)
    }

    /// A callback could not hand its buffer back while playing.
    pub(super) fn note_enqueue_failed(&self, status: i32) {
        self.enqueue_failed.store(status, SeqCst);
        self.wake();
    }

    pub(super) fn take_enqueue_failed(&self) -> Option<i32> {
        Some(self.enqueue_failed.swap(0, SeqCst)).filter(|&status| status != 0)
    }

    /// A line for the log. A line after the final report's footer would break its
    /// readers (scripts/live-gates/hvf_host_tail.py), so the supervisor never
    /// prints: the producer does, at its next write. A line still waiting at
    /// teardown is dropped.
    pub(super) fn notice(&self, line: String) {
        let mut notices = self.notices.lock().unwrap_or_else(PoisonError::into_inner);
        if notices.len() == MAX_NOTICES {
            let is_status = |line: &String| line.starts_with(STATUS_PREFIX);
            let keep_first = !is_status(&line) && notices.iter().rposition(is_status) == Some(0);
            notices.remove(usize::from(keep_first));
        }
        notices.push(line);
        self.has_notices.store(true, Release);
    }

    /// The lines waiting since the last call: one relaxed load while none waits.
    pub(super) fn take_notices(&self) -> Vec<String> {
        if !self.has_notices.load(Relaxed) || !self.has_notices.swap(false, Acquire) {
            return Vec::new();
        }
        std::mem::take(&mut *self.notices.lock().unwrap_or_else(PoisonError::into_inner))
    }

    pub(super) fn request_stop(&self) {
        self.stop.store(true, SeqCst);
        self.wake();
    }

    pub(super) fn stopping(&self) -> bool {
        self.stop.load(SeqCst)
    }
}

#[cfg(test)]
#[path = "hda_coreaudio_watch_tests.rs"]
mod tests;
