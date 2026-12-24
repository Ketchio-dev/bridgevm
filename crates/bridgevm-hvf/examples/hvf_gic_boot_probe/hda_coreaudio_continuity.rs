//! Playback-continuity counters for the CoreAudio output callback.
//!
//! The callback fills each 10 ms AudioQueue buffer from the ring and leaves
//! silence wherever the ring cannot: the ring holds fewer bytes than the
//! buffer (an underrun, partial or whole), or another callback consumes the ring
//! and the non-waiting consumer guard fails (a whole silent buffer). frames_rendered and
//! drops cannot see either, so A5 and T17 pass on gapped playback. These
//! counters make the gaps measurable; teardown prints them as their own
//! `hda CoreAudio continuity:` record after the unchanged stats record.
//!
//! Silence counts only inside a playback span, and only once later guest PCM
//! in the same span proves it was a gap rather than the end of playback:
//!
//! - a span opens at the first callback that delivers guest PCM, so warm-up
//!   silence before the guest streams, and the start-threshold silence before
//!   playback is primed (`hda_coreaudio_prefill.rs`), is never counted;
//! - a span closes when the stopped stream drains, including a stop with
//!   the ring already empty, and at teardown; silence after a span's last
//!   PCM is never counted.
//!
//! Record fields, all counted inside spans before teardown began:
//!
//! - `active_callbacks`: callbacks from a span's first PCM-delivering callback
//!   through its last one;
//! - `underrun_callbacks`: those that substituted any silence that later PCM
//!   followed, partial or whole buffers, contention included;
//! - `underrun_frames`: the silent frames they substituted;
//! - `contention_callbacks`: underrun callbacks left wholly silent because
//!   try_lock found the producer holding the ring;
//! - `gaps`: maximal silent runs, each ended by guest PCM;
//! - `max_gap_frames`: the longest such run in frames;
//! - `stream_stops`: guest stream stops reported to the sink, at any time;
//! - `callback_frames`: frames per callback buffer (480, 10 ms at 48 kHz).
//!
//! Only the callback thread changes span state and the counted tallies; the
//! producer only marks the stream fed or stopped. Every update is a relaxed
//! atomic, so the real-time thread never allocates, locks or waits for them.

use super::hda_coreaudio_stats::Shared;
use super::AUDIO_QUEUE_BUFFER_BYTES;
use super::BYTES_PER_FRAME;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering::Relaxed};
use std::time::{Duration, Instant};

const PREFIX: &str = "hda CoreAudio continuity:";
const FRAME_BYTES: usize = BYTES_PER_FRAME as usize;
const CALLBACK_FRAMES: u64 = (AUDIO_QUEUE_BUFFER_BYTES / BYTES_PER_FRAME) as u64;

/// What one output callback put into its already-silent buffer.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum CallbackFill {
    /// Another consumer owns the ring; the buffer stays silent.
    Contended { capacity_bytes: usize },
    /// `stream_ended` means this callback drained the stopped stream’s last frame.
    Drained {
        pcm_bytes: usize,
        capacity_bytes: usize,
        stream_ended: bool,
    },
}

/// Callbacks, underrun callbacks, underrun frames and contention callbacks.
type Counts = [u64; 4];

/// `pending` holds silence no later PCM has yet proven to be a gap;
/// `committed` is what the record reports.
#[derive(Default)]
struct Tally([AtomicU64; 4]);

impl Tally {
    fn add(&self, counts: Counts) {
        for (counter, count) in self.0.iter().zip(counts) {
            counter.fetch_add(count, Relaxed);
        }
    }

    fn take(&self) -> Counts {
        self.0.each_ref().map(|counter| counter.swap(0, Relaxed))
    }

    fn load(&self) -> Counts {
        self.0.each_ref().map(|counter| counter.load(Relaxed))
    }
}

pub(super) struct ContinuityCounters {
    base: Instant,
    /// Nanoseconds after `base`; 0 before the first callback.
    last_callback: AtomicU64,
    stopping: AtomicBool,
    /// Guest PCM reached the ring since the guest last stopped its stream.
    /// Written before PCM release-publication and read after the consumer's
    /// acquire snapshot. A stop may land at any time, independently of PCM.
    streaming: AtomicBool,
    stopped_empty: AtomicBool,
    in_span: AtomicBool,
    committed: Tally,
    pending: Tally,
    gaps: AtomicU64,
    max_gap_frames: AtomicU64,
    stream_stops: AtomicU64,
}

impl Default for ContinuityCounters {
    fn default() -> Self {
        Self {
            base: Instant::now(),
            last_callback: AtomicU64::new(0),
            stopping: AtomicBool::new(false),
            streaming: AtomicBool::new(false),
            stopped_empty: AtomicBool::new(false),
            in_span: AtomicBool::new(false),
            committed: Tally::default(),
            pending: Tally::default(),
            gaps: AtomicU64::new(0),
            max_gap_frames: AtomicU64::new(0),
            stream_stops: AtomicU64::new(0),
        }
    }
}

impl ContinuityCounters {
    /// Mark incoming PCM before release-publishing its frames.
    pub(super) fn note_pcm_written(&self) {
        self.streaming.store(true, Relaxed);
    }

    /// The guest stopped its playback stream (HdaPcmSink::stream_stopped).
    pub(super) fn note_stream_stopped(&self) {
        self.note_stream_reset();
        self.stream_stops.fetch_add(1, Relaxed);
    }

    /// A generation ended, including reset after a DMA halt; not a RUN-stop count.
    pub(super) fn note_stream_reset(&self) {
        self.streaming.store(false, Relaxed);
    }

    /// Unlike streaming, this boundary survives the next PCM publication.
    pub(super) fn note_stopped_empty(&self) {
        self.stopped_empty.store(true, Relaxed);
    }

    pub(super) fn stream_idle(&self) -> bool {
        !self.streaming.load(Relaxed)
    }

    /// When the queue last asked for a buffer. Output supervisor only.
    pub(super) fn last_callback(&self) -> Option<Instant> {
        let at = self.last_callback.load(Relaxed);
        (at != 0).then(|| self.base + Duration::from_nanos(at))
    }

    /// Teardown began: later callbacks and still-pending silence never count.
    pub(super) fn begin_stopping(&self) {
        self.stopping.store(true, Relaxed);
    }

    /// Count one output callback. Callback thread only.
    pub(super) fn record(&self, fill: CallbackFill) {
        if self.stopping.load(Relaxed) {
            return;
        }
        let (pcm_bytes, capacity_bytes, stream_ended, contended) = match fill {
            CallbackFill::Contended { capacity_bytes } => (0, capacity_bytes, false, true),
            CallbackFill::Drained {
                pcm_bytes,
                capacity_bytes,
                stream_ended,
            } => (pcm_bytes, capacity_bytes, stream_ended, false),
        };
        if pcm_bytes > 0 {
            // Guest PCM follows the pending silence, so that silence was a gap.
            self.commit_pending();
            self.committed.add([1, 0, 0, 0]);
            self.in_span.store(true, Relaxed);
        } else if self.in_span.load(Relaxed) {
            self.pending.add([1, 0, 0, 0]);
        } else {
            return;
        }
        let silent_frames = capacity_bytes
            .saturating_sub(pcm_bytes)
            .div_ceil(FRAME_BYTES) as u64;
        if stream_ended {
            // The next sound’s prefill silence is not a gap in this one.
            self.end_span();
            return;
        }
        if silent_frames == 0 {
            return;
        }
        self.pending
            .add([0, 1, silent_frames, u64::from(contended)]);
    }

    fn end_span(&self) {
        self.pending.take();
        self.in_span.store(false, Relaxed);
    }

    fn commit_pending(&self) {
        let gap = self.pending.take();
        let [_, _, silent_frames, _] = gap;
        if silent_frames > 0 {
            self.gaps.fetch_add(1, Relaxed);
            self.max_gap_frames.fetch_max(silent_frames, Relaxed);
        }
        self.committed.add(gap);
    }

    pub(super) fn snapshot(&self) -> ContinuitySnapshot {
        let [active_callbacks, underrun_callbacks, underrun_frames, contention_callbacks] =
            self.committed.load();
        ContinuitySnapshot {
            active_callbacks,
            underrun_callbacks,
            underrun_frames,
            contention_callbacks,
            gaps: self.gaps.load(Relaxed),
            max_gap_frames: self.max_gap_frames.load(Relaxed),
            stream_stops: self.stream_stops.load(Relaxed),
            callback_frames: CALLBACK_FRAMES,
        }
    }
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub(super) struct ContinuitySnapshot {
    pub(super) active_callbacks: u64,
    pub(super) underrun_callbacks: u64,
    pub(super) underrun_frames: u64,
    pub(super) contention_callbacks: u64,
    pub(super) gaps: u64,
    pub(super) max_gap_frames: u64,
    pub(super) stream_stops: u64,
    pub(super) callback_frames: u64,
}

impl ContinuitySnapshot {
    /// The host record; scripts/live-gates/hvf_host_tail.py pins its grammar.
    pub(super) fn record(&self) -> String {
        format!(
            "{PREFIX} active_callbacks={} underrun_callbacks={} underrun_frames={} contention_callbacks={} gaps={} max_gap_frames={} stream_stops={} callback_frames={}",
            self.active_callbacks,
            self.underrun_callbacks,
            self.underrun_frames,
            self.contention_callbacks,
            self.gaps,
            self.max_gap_frames,
            self.stream_stops,
            self.callback_frames
        )
    }
}

/// Fill one silent callback buffer from the ring without waiting, and record
/// what it received. Runs on CoreAudio's real-time callback thread.
pub(super) fn fill_and_record(destination: &mut [u8], shared: &Shared) {
    let capacity_bytes = destination.len();
    let continuity = &shared.continuity;
    let now = continuity.base.elapsed().as_nanos() as u64;
    continuity.last_callback.store(now, Relaxed);
    let mut ring = match shared.ring.try_consumer() {
        Some(ring) => ring,
        None => {
            return continuity.record(CallbackFill::Contended { capacity_bytes });
        }
    };
    // The ring was empty at the stop. PCM published since can be resumed
    // frames or a terminal fragment padded by a later reset. Close the old
    // span before draining either, leaving playback state to the consumer.
    if continuity.stopped_empty.swap(false, Relaxed) {
        shared.prefill.reset();
        continuity.end_span();
    }
    let stream_idle = continuity.stream_idle();
    let pcm_bytes = shared
        .prefill
        .drain(&mut ring, destination, stream_idle, |frames, bytes| {
            shared.record_trim(frames, bytes)
        });
    let fill = CallbackFill::Drained {
        pcm_bytes,
        capacity_bytes,
        stream_ended: stream_idle && ring.is_empty(),
    };
    drop(ring);
    continuity.record(fill);
}

#[cfg(test)]
#[path = "hda_coreaudio_continuity_tests.rs"]
mod tests;
