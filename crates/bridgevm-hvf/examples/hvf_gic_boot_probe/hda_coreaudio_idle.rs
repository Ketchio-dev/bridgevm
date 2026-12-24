//! When the output AudioQueue pauses, without any CoreAudio call.
//!
//! A running queue keeps the Mac's output device running, and coreaudiod holds
//! a PreventUserIdleSystemSleep assertion for this process all the while, so a
//! VM whose guest played nothing kept the Mac from idle sleep. The supervisor
//! (hda_coreaudio_output.rs) pauses the queue once the guest has written no PCM
//! for between `IDLE_PAUSE` and twice that, and starts it again at the next
//! write. A VM pause can leave a short sound below prefill with RUN still set.
//! A later guest stop or reset with buffered PCM counts as a write too, so the
//! queue can drain even if the guest never supplies another frame.

use super::hda_coreaudio_rebuild::Signals;
use std::sync::atomic::{
    AtomicBool, AtomicU64,
    Ordering::{Acquire, Relaxed, Release, SeqCst},
};
use std::sync::{Mutex, OnceLock, PoisonError};
use std::thread::Thread;
use std::time::{Duration, Instant};

pub(super) const IDLE_PAUSE: Duration = Duration::from_secs(1);
/// Supervisor lines kept for the producer; later ones are dropped.
const MAX_NOTICES: usize = 8;

/// What the supervisor does to the queue.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum Step {
    Pause,
    Start,
}

/// Pause after a quiet `IDLE_PAUSE`, start at the next write. The supervisor
/// sees the sink's write count only when it wakes, so a pause comes between
/// one and two `IDLE_PAUSE` after the last write.
pub(super) struct IdleGate {
    writes: u64,
    quiet_since: Instant,
    paused: bool,
}

impl IdleGate {
    /// A running queue, with `writes` PCM writes seen so far.
    pub(super) fn new(writes: u64, now: Instant) -> Self {
        Self {
            writes,
            quiet_since: now,
            paused: false,
        }
    }

    /// What the queue needs at `now`, given the sink's write count.
    pub(super) fn step(&mut self, writes: u64, now: Instant) -> Option<Step> {
        if writes != self.writes {
            self.writes = writes;
            self.quiet_since = now;
            return std::mem::take(&mut self.paused).then_some(Step::Start);
        }
        if self.paused || now.saturating_duration_since(self.quiet_since) < IDLE_PAUSE {
            return None;
        }
        self.paused = true;
        Some(Step::Pause)
    }

    pub(super) fn paused(&self) -> bool {
        self.paused
    }

    /// How long the supervisor may sleep: until the queue could turn idle, or
    /// `None` while it is paused, since the next write wakes the supervisor.
    pub(super) fn sleep(&self, now: Instant) -> Option<Duration> {
        (!self.paused).then(|| (self.quiet_since + IDLE_PAUSE).saturating_duration_since(now))
    }
}

/// What the producer, the callback, the default-output listener, the
/// supervisor and the sink's teardown share. The producer's part is one atomic
/// add and one load per write, under the platform lock; it unparks the
/// supervisor only while the queue is paused.
#[derive(Default)]
pub(super) struct OutputControl {
    writes: AtomicU64,
    paused: AtomicBool,
    stop: AtomicBool,
    default_output_changed: AtomicBool,
    enqueue_failed: AtomicBool,
    supervisor: OnceLock<Thread>,
    notices: Mutex<Vec<String>>,
    has_notices: AtomicBool,
}

impl OutputControl {
    /// The sink wrote PCM or requested a drain of buffered PCM. Producer only.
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

    /// The thread that `wake` unparks. Set by the supervisor itself before its
    /// first pause, so a write that sees a pause always finds it.
    pub(super) fn register_supervisor(&self, thread: Thread) {
        let _ = self.supervisor.set(thread);
    }

    pub(super) fn wake(&self) {
        if let Some(thread) = self.supervisor.get() {
            thread.unpark();
        }
    }

    /// The Mac's default output changed. Listener thread.
    pub(super) fn note_default_output_changed(&self) {
        self.default_output_changed.store(true, SeqCst);
        self.wake();
    }

    /// A callback could not hand its buffer back to the queue while playing.
    pub(super) fn note_enqueue_failed(&self) {
        self.enqueue_failed.store(true, SeqCst);
        self.wake();
    }

    /// What arrived since the supervisor last asked. Supervisor only.
    pub(super) fn take_signals(&self) -> Signals {
        Signals {
            default_output_changed: self.default_output_changed.swap(false, SeqCst),
            start_failed: false,
            enqueue_failed: self.enqueue_failed.swap(false, SeqCst),
        }
    }

    /// A line for the log. The supervisor never prints: a line it printed
    /// after the final report's footer would end every reader's host tail
    /// (scripts/live-gates/hvf_host_tail.py). The producer prints it at its
    /// next write instead, which runs under the platform lock and only before
    /// that footer. A line still waiting at teardown is dropped.
    pub(super) fn notice(&self, line: String) {
        let mut notices = self.notices.lock().unwrap_or_else(PoisonError::into_inner);
        if notices.len() < MAX_NOTICES {
            notices.push(line);
        }
        self.has_notices.store(true, Release);
    }

    /// The lines waiting since the last call. Producer only: one relaxed load
    /// per write while none waits.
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
#[path = "hda_coreaudio_idle_tests.rs"]
mod tests;
