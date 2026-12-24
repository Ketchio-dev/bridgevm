//! Start threshold for CoreAudio playback.
//!
//! HDA polling supplies guest PCM in bursts while the output callback empties
//! the ring every 10 ms. Without a reserve, the first stall after playback
//! starts leaves a partial buffer silent: gaps then come from the start of
//! each span, not from its length. The callback therefore leaves its buffer silent until the ring holds
//! `PREFILL_BYTES`, and then drains it. That silence comes before the
//! continuity span opens, so it is start latency, not a gap.
//!
//! A stopped stream flushes whatever the ring still holds, so a sound shorter
//! than the threshold still plays. Playback re-primes once a stopped stream has
//! drained, even on an exact buffer boundary, and after an underrun, as the
//! microphone does. A late poll hands over the time it missed, which refills the
//! reserve at once; a VM pause or a faster output clock does not, and playing on
//! without a reserve would turn every later stall into a gap.
//!
//! The guest's PCM arrives on the Mac's clock and plays on the output device's,
//! and an underrun's silence delays everything after it, so the buffered delay
//! can only grow while a stream runs, towards the ring's half second. Above
//! `HIGH_WATER_BYTES` the oldest audio is dropped back to the start threshold,
//! as the microphone does (hda_microphone.rs), and counted as a ring-full drop
//! (hda_coreaudio_stats.rs). Earlier runs peaked at 86 ms (43 timing records,
//! median 53 ms).

use std::sync::atomic::AtomicBool;
use std::sync::atomic::Ordering::Relaxed;

use super::hda_coreaudio_atomic_ring::Consumer;
use super::AUDIO_QUEUE_BUFFER_BYTES;

/// Four callback buffers, 40 ms at 48 kHz stereo s16le.
pub(super) const PREFILL_BYTES: usize = 4 * AUDIO_QUEUE_BUFFER_BYTES as usize;
/// 120 ms at 48 kHz stereo s16le.
pub(super) const HIGH_WATER_BYTES: usize = 12 * AUDIO_QUEUE_BUFFER_BYTES as usize;

pub(super) struct Prefill {
    threshold: usize,
    primed: AtomicBool,
}

impl Prefill {
    pub(super) const fn new(threshold: usize) -> Self {
        Self {
            threshold,
            primed: AtomicBool::new(false),
        }
    }

    pub(super) fn reset(&self) {
        self.primed.store(false, Relaxed);
    }

    /// Drain the ring into one callback buffer once playback is primed, and
    /// return the PCM bytes copied. Callback thread only, under the consumer guard.
    pub(in crate::hda_coreaudio) fn drain(
        &self,
        ring: &mut Consumer<'_>,
        destination: &mut [u8],
        stream_idle: bool,
        on_trim: impl FnOnce(usize, usize),
    ) -> usize {
        let flush = stream_idle && !ring.is_empty();
        if !self.primed.load(Relaxed) && ring.len() < self.threshold && !flush {
            return 0;
        }
        if !stream_idle && ring.len() > HIGH_WATER_BYTES {
            let (frames, bytes) = ring.trim(ring.len() - self.threshold);
            on_trim(frames, bytes);
        }
        let pcm_bytes = ring.drain_into(destination);
        let ran_dry = pcm_bytes < destination.len();
        self.primed
            .store(!ran_dry && !(stream_idle && ring.is_empty()), Relaxed);
        pcm_bytes
    }
}

#[cfg(test)]
mod tests {
    use super::super::hda_coreaudio_atomic_ring::AtomicPcmRing;
    use super::super::hda_coreaudio_continuity::fill_and_record;
    use super::super::hda_coreaudio_producer::PcmProducer;
    use super::super::hda_coreaudio_stats::Shared;
    use super::*;

    const FULL: usize = AUDIO_QUEUE_BUFFER_BYTES as usize;

    fn fed(shared: &Shared, bytes: usize) {
        PcmProducer::default().write(&vec![0x5a; bytes], shared, 16 * FULL);
    }

    fn fill(shared: &Shared) -> usize {
        let mut buffer = vec![0u8; FULL];
        fill_and_record(&mut buffer, shared);
        buffer.iter().filter(|&&byte| byte == 0x5a).count()
    }

    #[test]
    fn playback_waits_for_the_threshold_and_that_silence_is_not_a_gap() {
        let shared = Shared::new(16 * FULL, PREFILL_BYTES);
        fed(&shared, PREFILL_BYTES - 4);
        assert_eq!(
            fill(&shared),
            0,
            "below the threshold the buffer stays silent"
        );
        assert_eq!(fill(&shared), 0);
        fed(&shared, 4);
        assert_eq!(fill(&shared), FULL, "the threshold starts playback");
        let snapshot = shared.continuity.snapshot();
        assert_eq!((snapshot.gaps, snapshot.underrun_callbacks), (0, 0));
    }

    #[test]
    fn a_primed_stream_absorbs_a_producer_stall_up_to_the_reserve() {
        let shared = Shared::new(16 * FULL, PREFILL_BYTES);
        fed(&shared, PREFILL_BYTES);
        for _ in 0..PREFILL_BYTES / FULL {
            assert_eq!(
                fill(&shared),
                FULL,
                "the reserve covers a stall of the same length"
            );
        }
        fed(&shared, FULL);
        assert_eq!(fill(&shared), FULL);
        assert_eq!(shared.continuity.snapshot().gaps, 0);
    }

    /// A VM pause drains the ring with RUN still set, and no paused time is played later.
    #[test]
    fn a_stream_that_ran_dry_gets_its_whole_reserve_back() {
        let shared = Shared::new(16 * FULL, PREFILL_BYTES);
        fed(&shared, PREFILL_BYTES);
        for _ in 0..PREFILL_BYTES / FULL + 1 {
            fill(&shared);
        }
        for _ in 0..8 {
            fed(&shared, FULL);
            fill(&shared);
        }
        for stalled in 0..3 {
            assert_eq!(fill(&shared), FULL, "stalled callback {stalled}");
        }
    }

    /// An output clock faster than the Mac's eats the reserve. The 1000 ppm here only keeps the
    /// run short: 40 ms of reserve last 40 s.
    #[test]
    fn a_fast_output_clock_costs_a_rare_pause_not_repeated_clicks() {
        let shared = Shared::new(16 * FULL, PREFILL_BYTES);
        let mut callback_us = 0;
        for tick in 0..100 * 200 {
            // Each 5 ms tick runs 0 to 4 ms late.
            let tick_us = tick * 5_000 + tick * 7 % 5 * 1_000;
            while callback_us < tick_us {
                fill(&shared);
                callback_us += 9_990;
            }
            fed(&shared, FULL / 2);
        }
        let gaps = shared.continuity.snapshot().gaps;
        assert!((1..=3).contains(&gaps), "{gaps} gaps in 100 s");
    }

    // Stopped short sounds flush and the next stream retains the start threshold.

    #[test]
    fn a_stopped_stream_flushes_a_short_sound_and_then_re_primes() {
        let shared = Shared::new(16 * FULL, PREFILL_BYTES);
        fed(&shared, FULL / 2);
        assert_eq!(fill(&shared), 0);
        shared.continuity.note_stream_stopped();
        assert_eq!(
            fill(&shared),
            FULL / 2,
            "a stopped stream plays what it left"
        );
        fed(&shared, FULL);
        assert_eq!(
            fill(&shared),
            0,
            "the next stream waits for the threshold again"
        );
    }

    #[test]
    fn a_stop_exactly_on_a_buffer_boundary_still_primes_the_next_sound() {
        let shared = Shared::new(16 * FULL, PREFILL_BYTES);
        fed(&shared, 2 * FULL);
        shared.continuity.note_stream_stopped();
        assert_eq!(fill(&shared), FULL);
        assert_eq!(fill(&shared), FULL, "flush the complete last buffer");

        // The next sound starts before another callback observes an empty ring.
        fed(&shared, FULL / 2);
        assert_eq!(fill(&shared), 0, "keep the first fragment until primed");
        fed(&shared, PREFILL_BYTES - FULL / 2);
        for _ in 0..PREFILL_BYTES / FULL {
            assert_eq!(fill(&shared), FULL, "play the entire new sound");
        }
        assert!(shared.ring.is_empty());
        let counters = shared.continuity.snapshot();
        assert_eq!(counters.active_callbacks, 6);
        assert_eq!(counters.gaps, 0);
    }

    /// A delay that crept past the high water while the stream ran (underruns, the two clocks) is
    /// cut back to the start threshold by dropping the oldest audio: lip sync slipped towards half
    /// a second and stayed there.
    #[test]
    fn a_running_stream_buffered_past_the_high_water_drops_its_oldest_audio() {
        let prefill = Prefill::new(PREFILL_BYTES);
        let ring = AtomicPcmRing::new(64 * FULL);
        let frames = |first: u32, bytes: usize| -> Vec<u8> {
            (first..first + (bytes / 4) as u32)
                .flat_map(u32::to_le_bytes)
                .collect()
        };
        let buffered = HIGH_WATER_BYTES + 8 * FULL;
        assert!(ring
            .producer()
            .publish_parts(&frames(0, buffered), &[], 64 * FULL));
        let mut consumer = ring.try_consumer().unwrap();
        let mut destination = vec![0u8; FULL];
        assert_eq!(
            prefill.drain(
                &mut consumer,
                &mut destination,
                false,
                |_, bytes| assert_eq!(bytes, buffered - PREFILL_BYTES)
            ),
            FULL
        );
        let first = u32::from_le_bytes(destination[..4].try_into().unwrap());
        assert_eq!(
            first as usize,
            (buffered - PREFILL_BYTES) / 4,
            "plays from the newest 40 ms"
        );
        assert_eq!(consumer.len(), PREFILL_BYTES - FULL);
        // At the high water itself, nothing is dropped.
        drop(consumer);
        let ring = AtomicPcmRing::new(64 * FULL);
        assert!(ring
            .producer()
            .publish_parts(&frames(0, HIGH_WATER_BYTES), &[], 64 * FULL));
        let mut consumer = ring.try_consumer().unwrap();
        assert_eq!(
            prefill.drain(&mut consumer, &mut destination, false, |_, _| panic!(
                "unexpected trim"
            )),
            FULL
        );
        assert_eq!(u32::from_le_bytes(destination[..4].try_into().unwrap()), 0);
    }
}
