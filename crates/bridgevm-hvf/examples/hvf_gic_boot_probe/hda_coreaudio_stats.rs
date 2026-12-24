//! What the producer, the output callback and the supervisor share, and the
//! `hda CoreAudio stats:` record.
//!
//! Every frame counts once: in `frames_rendered` when the ring kept it for
//! playback, else in `dropped_bytes`. `drops` is losses: `format_drops`, a write in
//! a format the sink cannot play, and `ring_full_drops`, a write the full ring
//! rejected or the oldest audio cut above the high water (hda_coreaudio_playback.rs).

use std::sync::atomic::{AtomicU64, Ordering::Relaxed};

use super::hda_audio_queue::FRAME_BYTES;
use super::hda_coreaudio_atomic_ring::AtomicPcmRing;
use super::hda_coreaudio_playback::Playback;
use super::hda_coreaudio_watch::OutputControl;

pub(super) struct Shared {
    pub(super) ring: AtomicPcmRing,
    pub(super) playback: Playback,
    pub(super) output: OutputControl,
    pub(super) frames_rendered: AtomicU64,
    dropped_bytes: AtomicU64,
    format_drops: AtomicU64,
    ring_full_drops: AtomicU64,
    /// Buffers a callback could not hand back while playing.
    pub(super) enqueue_errors: AtomicU64,
}

impl Shared {
    pub(super) fn new(ring_bytes: usize, prefill_bytes: usize) -> Self {
        Self {
            ring: AtomicPcmRing::new(ring_bytes),
            playback: Playback::new(prefill_bytes),
            output: OutputControl::default(),
            frames_rendered: AtomicU64::new(0),
            dropped_bytes: AtomicU64::new(0),
            format_drops: AtomicU64::new(0),
            ring_full_drops: AtomicU64::new(0),
            enqueue_errors: AtomicU64::new(0),
        }
    }

    pub(super) fn record_format_drop(&self, bytes: usize) {
        self.format_drops.fetch_add(1, Relaxed);
        self.dropped_bytes.fetch_add(bytes as u64, Relaxed);
    }

    pub(super) fn record_ring_full_drop(&self, bytes: usize) {
        self.ring_full_drops.fetch_add(1, Relaxed);
        self.dropped_bytes.fetch_add(bytes as u64, Relaxed);
    }

    /// Frames that were counted as rendered and then cut. The producer counts a
    /// batch just after it publishes it, so this may come first: the sum wraps back
    /// once both ran, and it is read only after the queue closed.
    pub(super) fn record_trim(&self, bytes: usize) {
        self.frames_rendered
            .fetch_sub((bytes / FRAME_BYTES) as u64, Relaxed);
        self.record_ring_full_drop(bytes);
    }

    /// The stats record; B7 and T17 parse exactly these fields in this order. A
    /// closing queue's callbacks hand nothing back, so no stopping error can occur.
    pub(super) fn stats_record(&self, [stop, dispose]: [i32; 2]) -> String {
        let frames = self.frames_rendered.load(Relaxed);
        let bytes = self.dropped_bytes.load(Relaxed);
        let format = self.format_drops.load(Relaxed);
        let full = self.ring_full_drops.load(Relaxed);
        let errors = self.enqueue_errors.load(Relaxed);
        format!(
            "hda CoreAudio stats: frames_rendered={frames} drops={} dropped_bytes={bytes} format_drops={format} ring_full_drops={full} queue_stop_errors={} queue_dispose_errors={} callback_errors={errors} callback_active_errors={errors} callback_stopping_errors=0 callback_expected_stopping_errors=0 callback_unexpected_errors={errors} callback_stopping_invalid_run_state=0 callback_stopping_queue_invalidated=0 callback_stopping_enqueue_during_reset=0 callback_stopping_disposal_pending=0 callback_stopping_unclassified=0",
            format + full,
            u8::from(stop != 0),
            u8::from(dispose != 0),
        )
    }
}
