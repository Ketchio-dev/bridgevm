//! When the supervisor replaces the output queue, without any CoreAudio call.
//!
//! The queue names no device, so it plays on whatever was the Mac's default
//! output when it was created; nothing moved it later. Headphones connected
//! afterwards stayed silent, and a removed device left sound off until the VM
//! restarted. The supervisor (hda_coreaudio_output.rs) therefore builds a new
//! queue on the current default output, keeping the ring, and retires the old
//! one when:
//!
//! - the default output changed (a kAudioHardwarePropertyDefaultOutputDevice
//!   listener);
//! - starting the paused queue failed;
//! - a callback could not enqueue its buffer while playing, so the queue lost
//!   one of its three buffers;
//! - the queue stopped running while it should play. A paused queue still
//!   reports running, and a device may report its start late, so only a queue
//!   started at least `START_GRACE` earlier is asked;
//! - its callbacks stopped for `STALL` although it reports running, as the
//!   microphone checks (hda_microphone.rs). A queue without a callback since its
//!   start is left alone, so a silent device is not reopened in a loop.

use std::time::{Duration, Instant};

pub(super) const START_GRACE: Duration = Duration::from_millis(500);
/// A playing queue calls back every 10 ms.
const STALL: Duration = Duration::from_secs(2);

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum Rebuild {
    DefaultOutputChanged,
    StartFailed,
    EnqueueFailed,
    StoppedRunning,
}

impl Rebuild {
    pub(super) fn label(self) -> &'static str {
        match self {
            Self::DefaultOutputChanged => "the Mac's default output changed",
            Self::StartFailed => "the paused output did not start",
            Self::EnqueueFailed => "a buffer could not be queued",
            Self::StoppedRunning => "the output stopped running",
        }
    }
}

/// What the supervisor learned since its last step.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub(super) struct Signals {
    pub(super) default_output_changed: bool,
    pub(super) start_failed: bool,
    pub(super) enqueue_failed: bool,
}

/// The queue's run state as the supervisor last set it.
pub(super) struct Watch {
    started_at: Option<Instant>,
}

impl Watch {
    /// A queue started at `now`.
    pub(super) fn started(now: Instant) -> Self {
        Self {
            started_at: Some(now),
        }
    }

    pub(super) fn note_started(&mut self, now: Instant) {
        self.started_at = Some(now);
    }

    pub(super) fn note_paused(&mut self) {
        self.started_at = None;
    }

    /// Whether to replace the queue at `now`. `is_running` is asked only of a
    /// queue that should play and started at least `START_GRACE` earlier.
    pub(super) fn rebuild(
        &self,
        signals: Signals,
        now: Instant,
        last_callback: Option<Instant>,
        is_running: impl FnOnce() -> bool,
    ) -> Option<Rebuild> {
        if signals.default_output_changed {
            return Some(Rebuild::DefaultOutputChanged);
        }
        if signals.start_failed {
            return Some(Rebuild::StartFailed);
        }
        if signals.enqueue_failed {
            return Some(Rebuild::EnqueueFailed);
        }
        let started = self.started_at?;
        let stalled = last_callback
            .is_some_and(|at| at > started && now.saturating_duration_since(at) >= STALL);
        let settled = now.saturating_duration_since(started) >= START_GRACE;
        (stalled || settled && !is_running()).then_some(Rebuild::StoppedRunning)
    }
}

/// A queue as `replace` uses it: the AudioQueue in hda_coreaudio_output.rs,
/// a recording fake in the tests.
pub(super) trait Replaceable {
    /// Start or resume playing; the OSStatus.
    fn start(&self) -> i32;
    /// Mark retired, stop synchronously and dispose: none of this queue's
    /// callbacks runs once it returns.
    fn retire(self);
}

/// Put `fresh` in place of `current`. The old queue is retired and stopped
/// before the fresh one starts (when `play`), so two queues never drain the
/// ring or update the callback-thread counters at once. Returns the start's
/// OSStatus, 0 when not playing.
pub(super) fn replace<Q: Replaceable>(current: &mut Q, fresh: Q, play: bool) -> i32 {
    std::mem::replace(current, fresh).retire();
    if play {
        current.start()
    } else {
        0
    }
}

#[cfg(test)]
#[path = "hda_coreaudio_rebuild_tests.rs"]
mod tests;
