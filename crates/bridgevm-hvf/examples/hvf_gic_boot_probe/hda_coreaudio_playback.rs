//! The realtime half of playback: what each output callback plays.
//!
//! HDA polls supply guest PCM in bursts while a callback empties 10 ms of the
//! ring at a time, so playback starts only once `PREFILL_BYTES` are buffered. A
//! stopped stream plays whatever it left, so a sound shorter than that is still
//! heard. Playback waits for the reserve again once a stopped stream has drained,
//! even on an exact buffer boundary, and after an underrun, as the microphone does.
//! A late poll hands over the time it missed, which refills the reserve at once; a
//! VM pause or a faster output clock does not, and playing on without a reserve
//! would turn every later stall into a gap.
//!
//! An underrun's silence delays everything after it, and the Mac's clock may run
//! ahead of the output's, so the delay can only grow while a stream runs. Above
//! `HIGH_WATER_BYTES` the oldest audio is dropped back to the reserve. Earlier
//! runs peaked at 86 ms (43 timing records, median 53 ms).
//!
//! The `hda CoreAudio continuity:` record counts the silence a listener heard as a
//! gap. A span opens at the first callback that plays PCM and closes once a stopped
//! stream has drained; silence counts only when later PCM in the same span proves
//! it was a gap. Fields: `active_callbacks` in a span; `underrun_callbacks` that
//! substituted `underrun_frames` of silence, `contention_callbacks` of them because
//! another callback held the ring; `gaps`, unbroken runs of silence, and
//! `max_gap_frames`, the longest; `stream_stops` by the guest; `callback_frames`
//! per buffer.
//!
//! Nothing here locks, allocates, waits or prints. The producer writes only the
//! flags in the first group below; the rest belongs to the callback.

use std::sync::atomic::{
    AtomicBool, AtomicU64, AtomicU8,
    Ordering::{Acquire, Relaxed, Release},
};
use std::time::{Duration, Instant};

use super::hda_audio_queue::{BUFFER_BYTES, FRAME_BYTES};
use super::hda_coreaudio_stats::Shared;

/// Four callback buffers, 40 ms.
pub(super) const PREFILL_BYTES: usize = 4 * BUFFER_BYTES;
/// 120 ms.
pub(super) const HIGH_WATER_BYTES: usize = 12 * BUFFER_BYTES;

/// Callbacks, underrun callbacks, underrun frames and contention callbacks.
type Tally = [AtomicU64; 4];

pub(super) struct Playback {
    /// PCM arrived since the guest last stopped its stream. Set before the PCM is
    /// published and read after the consumer took its snapshot.
    streaming: AtomicBool,
    /// The stream stopped on an empty ring. Unlike `streaming`, the next PCM does
    /// not hide this from the callback.
    stopped_empty: AtomicBool,
    stream_stops: AtomicU64,
    /// First audible frame in the ring's stream; MAX while muted.
    audible_from: AtomicU64,
    volume: AtomicU8,
    prefill: usize,
    primed: AtomicBool,
    in_span: AtomicBool,
    counted: Tally,
    /// Silence that no later PCM has proven to be a gap yet.
    pending: Tally,
    gaps: AtomicU64,
    max_gap_frames: AtomicU64,
    created: Instant,
    /// Nanoseconds after `created`; 0 before the first callback.
    last_callback: AtomicU64,
}

impl Playback {
    pub(super) fn new(prefill: usize) -> Self {
        Self {
            streaming: AtomicBool::new(false),
            stopped_empty: AtomicBool::new(false),
            stream_stops: AtomicU64::new(0),
            audible_from: AtomicU64::new(0),
            volume: AtomicU8::new(100),
            prefill,
            primed: AtomicBool::new(false),
            in_span: AtomicBool::new(false),
            counted: Tally::default(),
            pending: Tally::default(),
            gaps: AtomicU64::new(0),
            max_gap_frames: AtomicU64::new(0),
            created: Instant::now(),
            last_callback: AtomicU64::new(0),
        }
    }

    /// Only the producer changes this. On unmute, keep the reserve silent even
    /// if no callback ran during mute or there was too little PCM to prime.
    pub(super) fn set_volume(&self, percent: u8, next_frame: u64) {
        if percent == 0 {
            self.audible_from.store(u64::MAX, Relaxed);
        } else {
            self.volume.store(percent, Relaxed);
            if self.audible_from.load(Relaxed) == u64::MAX {
                // Publish the new level before the callback lets the first frame through.
                self.audible_from.store(next_frame, Release);
            }
        }
    }

    /// Before PCM is published.
    pub(super) fn note_pcm(&self) {
        self.streaming.store(true, Relaxed);
    }

    /// The guest stopped or reset its stream: what is buffered plays out.
    pub(super) fn note_stream_ended(&self) {
        self.streaming.store(false, Relaxed);
    }

    pub(super) fn note_stream_stop(&self) {
        self.stream_stops.fetch_add(1, Relaxed);
    }

    pub(super) fn note_stopped_empty(&self) {
        self.stopped_empty.store(true, Relaxed);
    }

    /// When the queue last asked for a buffer.
    pub(super) fn last_callback(&self) -> Option<Instant> {
        let at = self.last_callback.load(Relaxed);
        (at != 0).then(|| self.created + Duration::from_nanos(at))
    }

    /// Count one callback that played `pcm_bytes` of `capacity_bytes`.
    fn count(&self, pcm_bytes: usize, capacity_bytes: usize, drained: bool, contended: bool) {
        if pcm_bytes > 0 {
            // PCM follows the pending silence, so that silence was a gap.
            let gap = self.pending.each_ref().map(|n| n.swap(0, Relaxed));
            if gap[2] > 0 {
                self.gaps.fetch_add(1, Relaxed);
                self.max_gap_frames.fetch_max(gap[2], Relaxed);
            }
            add(&self.counted, gap);
            add(&self.counted, [1, 0, 0, 0]);
            self.in_span.store(true, Relaxed);
        } else if self.in_span.load(Relaxed) {
            add(&self.pending, [1, 0, 0, 0]);
        } else {
            return;
        }
        let silent_frames = (capacity_bytes - pcm_bytes).div_ceil(FRAME_BYTES) as u64;
        if drained {
            self.end_span();
        } else if silent_frames > 0 {
            add(&self.pending, [0, 1, silent_frames, u64::from(contended)]);
        }
    }

    fn end_span(&self) {
        for count in &self.pending {
            count.store(0, Relaxed);
        }
        self.in_span.store(false, Relaxed);
    }

    /// The `hda CoreAudio continuity:` record; the module comment defines its fields.
    pub(super) fn record(&self) -> String {
        let [active, underruns, frames, contended] =
            self.counted.each_ref().map(|n| n.load(Relaxed));
        format!(
            "hda CoreAudio continuity: active_callbacks={active} underrun_callbacks={underruns} underrun_frames={frames} contention_callbacks={contended} gaps={} max_gap_frames={} stream_stops={} callback_frames={}",
            self.gaps.load(Relaxed),
            self.max_gap_frames.load(Relaxed),
            self.stream_stops.load(Relaxed),
            BUFFER_BYTES / FRAME_BYTES
        )
    }
}

fn add(tally: &Tally, counts: [u64; 4]) {
    for (counter, count) in tally.iter().zip(counts) {
        counter.fetch_add(count, Relaxed);
    }
}

/// Fill one output buffer. Runs on CoreAudio's realtime thread.
pub(super) fn fill(buffer: &mut [u8], shared: &Shared) {
    let playback = &shared.playback;
    let now = playback.created.elapsed().as_nanos() as u64;
    playback.last_callback.store(now, Relaxed);
    buffer.fill(0);
    let Some(mut ring) = shared.ring.try_consumer() else {
        return playback.count(0, buffer.len(), false, true);
    };
    if playback.stopped_empty.swap(false, Relaxed) {
        // Anything buffered now belongs to the next sound.
        playback.primed.store(false, Relaxed);
        playback.end_span();
    }
    let ended = !playback.streaming.load(Relaxed);
    let ready = playback.primed.load(Relaxed) || ring.len() >= playback.prefill;
    let mut played = 0;
    if ready || ended {
        if !ended && ring.len() > HIGH_WATER_BYTES {
            let excess = ring.len() - playback.prefill;
            ring.discard(excess);
            shared.record_trim(excess);
        }
        let position = ring.read_position() as u64;
        played = ring.drain_into(buffer);
        // Mute the output, not the stream: priming and continuity still count PCM.
        let first = playback.audible_from.load(Acquire);
        if first > position {
            let silent = (first - position).min((played / FRAME_BYTES) as u64);
            buffer[..silent as usize * FRAME_BYTES].fill(0);
        }
        // Scale both channels on the callback's copy, including any prefilled sound.
        let volume = playback.volume.load(Relaxed);
        if volume < 100 && first != u64::MAX {
            for sample in buffer[..played].chunks_exact_mut(2) {
                let value = i32::from(i16::from_le_bytes([sample[0], sample[1]]));
                let scaled = value * i32::from(volume) / 100;
                sample.copy_from_slice(&(scaled as i16).to_le_bytes());
            }
        }
        let ran_dry = played < buffer.len();
        playback
            .primed
            .store(!ran_dry && !(ended && ring.is_empty()), Relaxed);
    }
    playback.count(played, buffer.len(), ended && ring.is_empty(), false);
}

#[cfg(test)]
#[path = "hda_coreaudio_playback_tests.rs"]
mod tests;
