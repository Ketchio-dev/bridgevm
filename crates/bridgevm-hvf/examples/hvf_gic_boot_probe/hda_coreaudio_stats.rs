//! Shared CoreAudio ring state and A5 telemetry.
//!
//! Every complete guest frame counts once: in `frames_rendered` when the ring
//! took it and kept it for playback, else in `dropped_bytes`. Each `drops` is one
//! loss, and the two kinds add up to it: `format_drops`, a write in a format
//! the sink cannot play, and `ring_full_drops`, audio lost because too much was
//! buffered. That is a write the full ring rejected, or the oldest audio cut
//! above the high water (hda_coreaudio_prefill.rs).

use std::sync::atomic::{AtomicU64, Ordering};

use super::hda_coreaudio_atomic_ring::AtomicPcmRing;
use super::hda_coreaudio_continuity::ContinuityCounters;
use super::hda_coreaudio_idle::OutputControl;
use super::hda_coreaudio_prefill::Prefill;
use super::hda_coreaudio_teardown::CallbackFailureCounters;
use super::BYTES_PER_FRAME;

pub(super) struct Shared {
    pub(super) ring: AtomicPcmRing,
    pub(super) frames_rendered: AtomicU64,
    dropped_writes: AtomicU64,
    dropped_bytes: AtomicU64,
    format_drops: AtomicU64,
    ring_full_drops: AtomicU64,
    pub(super) callback_failures: CallbackFailureCounters,
    pub(super) continuity: ContinuityCounters,
    pub(super) prefill: Prefill,
    pub(super) output: OutputControl,
}

impl Shared {
    pub(super) fn new(ring_capacity_bytes: usize, prefill_bytes: usize) -> Self {
        Self {
            ring: AtomicPcmRing::new(ring_capacity_bytes),
            frames_rendered: AtomicU64::new(0),
            dropped_writes: AtomicU64::new(0),
            dropped_bytes: AtomicU64::new(0),
            format_drops: AtomicU64::new(0),
            ring_full_drops: AtomicU64::new(0),
            callback_failures: CallbackFailureCounters::new(),
            continuity: ContinuityCounters::default(),
            prefill: Prefill::new(prefill_bytes),
            output: OutputControl::default(),
        }
    }

    fn record_drop(&self, bytes: usize) {
        self.dropped_writes.fetch_add(1, Ordering::Relaxed);
        self.dropped_bytes
            .fetch_add(bytes as u64, Ordering::Relaxed);
    }

    pub(super) fn record_format_drop(&self, bytes: usize) {
        self.format_drops.fetch_add(1, Ordering::Relaxed);
        self.record_drop(bytes);
    }

    pub(super) fn record_ring_full_drop(&self, bytes: usize) {
        self.ring_full_drops.fetch_add(1, Ordering::Relaxed);
        self.record_drop(bytes);
    }

    /// The callback cut `bytes` of the oldest audio: whole frames, which the
    /// producer counts as rendered (except a reset's zero-padded last frame,
    /// at most one per reset). The producer counts a batch just after it
    /// publishes it, so this may come first: the sum wraps back once both ran,
    /// and it is read only after the queue closed.
    pub(super) fn record_trim(&self, bytes: usize) {
        self.frames_rendered
            .fetch_sub(bytes as u64 / u64::from(BYTES_PER_FRAME), Ordering::Relaxed);
        self.record_ring_full_drop(bytes);
    }

    pub(super) fn print_stats(&self, lifecycle: [i32; 2]) {
        let load = |counter: &AtomicU64| counter.load(Ordering::Relaxed);
        let (frames, drops) = (load(&self.frames_rendered), load(&self.dropped_writes));
        let (bytes, format) = (load(&self.dropped_bytes), load(&self.format_drops));
        let ring_full = load(&self.ring_full_drops);
        self.callback_failures
            .print_stats(frames, drops, bytes, format, ring_full, lifecycle);
    }
}
#[cfg(test)]
#[path = "hda_coreaudio_framing_stats_tests.rs"]
mod tests;
