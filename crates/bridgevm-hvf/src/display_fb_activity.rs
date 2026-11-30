//! Whether the guest is presenting frames to a BVFB display file right now, for the VMM's vCPU timer
//! latency (the probe's `vcpu_latency.rs`). Two frames within [`PAIR`] start a stream, so an idle
//! desktop's caret blink (about two frames a second) does not; the stream lasts [`HOLD`] after the
//! last such pair.

use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
use std::sync::OnceLock;
use std::time::{Duration, Instant};

const PAIR: Duration = Duration::from_millis(100);
const HOLD: Duration = Duration::from_secs(1);

/// Times are nanoseconds since the process's first look, plus one, so 0 means "never".
struct Activity {
    last_frame: AtomicU64,
    stream_until: AtomicU64,
}

impl Activity {
    const fn new() -> Self {
        Self {
            last_frame: AtomicU64::new(0),
            stream_until: AtomicU64::new(0),
        }
    }

    fn note_frame_at(&self, at: u64) {
        let last = self.last_frame.swap(at, Relaxed);
        if last != 0 && at.saturating_sub(last) < PAIR.as_nanos() as u64 {
            self.stream_until
                .store(at + HOLD.as_nanos() as u64, Relaxed);
        }
    }

    fn streaming_at(&self, at: u64) -> bool {
        at < self.stream_until.load(Relaxed)
    }
}

static ACTIVITY: Activity = Activity::new();

fn now() -> u64 {
    static BASE: OnceLock<Instant> = OnceLock::new();
    BASE.get_or_init(Instant::now).elapsed().as_nanos() as u64 + 1
}

/// A writer published a frame.
pub(crate) fn note_frame() {
    ACTIVITY.note_frame_at(now());
}

/// Frames are streaming: two arrived within [`PAIR`] during the last [`HOLD`].
pub fn streaming() -> bool {
    ACTIVITY.streaming_at(now())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_stream_needs_two_close_frames_and_ends_a_second_after_the_last_pair() {
        let activity = Activity::new();
        let ms = |n: u64| 1 + n * 1_000_000;
        activity.note_frame_at(ms(0));
        assert!(!activity.streaming_at(ms(1)), "one frame is not a stream");
        activity.note_frame_at(ms(530));
        activity.note_frame_at(ms(1060));
        assert!(
            !activity.streaming_at(ms(1061)),
            "a caret blink is not a stream"
        );
        activity.note_frame_at(ms(1076));
        assert!(activity.streaming_at(ms(1077)), "two frames 16 ms apart");
        assert!(activity.streaming_at(ms(2075)));
        assert!(
            !activity.streaming_at(ms(2077)),
            "a second after the last pair"
        );
    }
}
