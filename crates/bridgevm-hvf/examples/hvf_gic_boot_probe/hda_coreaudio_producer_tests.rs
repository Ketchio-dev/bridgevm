//! Guest DMA to output buffers, without an AudioQueue: framing, stops and resets.

use super::super::hda_coreaudio_playback::{fill, PREFILL_BYTES};
use super::super::hda_coreaudio_watch::{QueueWatch, Step, IDLE_PAUSE};
use super::super::{hda_audio_queue::BUFFER_BYTES, RING_BYTES};
use super::*;
use bridgevm_hvf::fwcfg::GuestMemoryMut;
use bridgevm_hvf::hda::{HdaController, REG_GCTL, REG_SD_BDPL, REG_SD_CBL, REG_SD_CTL};
use bridgevm_hvf::hda::{REG_SD_FMT, REG_SD_LVI};
use bridgevm_hvf::platform_virt::FlatGuestRam;
use std::path::Path;
use std::time::{Duration, Instant};

const RUN: u64 = 1 << 1;

fn guest(ring: usize, prefill: usize) -> (Arc<Shared>, PcmProducer) {
    let shared = Arc::new(Shared::new(ring, prefill));
    let producer = PcmProducer::new(&shared);
    (shared, producer)
}

fn buffer<const N: usize>(shared: &Shared) -> [u8; N] {
    let mut buffer = [0; N];
    fill(&mut buffer, shared);
    buffer
}

/// frames_rendered, drops, dropped_bytes, format_drops and ring_full_drops.
fn stats(shared: &Shared) -> Vec<u64> {
    let record = shared.stats_record([0, 0]);
    let values = record.split(' ').filter_map(|field| field.split_once('='));
    values
        .take(5)
        .map(|(_, value)| value.parse().unwrap())
        .collect()
}

#[test]
fn every_split_of_the_stream_gives_the_same_bytes() {
    let source: Vec<u8> = (0..64).collect();
    for split in 1..64 {
        let (shared, mut producer) = guest(64, 0);
        producer.write(&source[..split]);
        producer.write(&source[split..]);
        assert_eq!(buffer::<64>(&shared)[..], source, "split at {split}");
        assert_eq!(stats(&shared), [16, 0, 0, 0, 0]);
    }
}

#[test]
fn quick_mute_keeps_the_reserve_and_a_split_frame_silent_after_unmute() {
    let (shared, mut producer) = guest(16, 16);
    producer.write(&[1; 4]);
    producer.set_muted(true);
    producer.write(&[2; 6]);
    // No callback between commands. The first fresh frame follows the split one.
    producer.set_muted(false);
    producer.write(&[3, 3, 4, 5, 6, 7]);
    producer.set_muted(false); // Repeated off must not silence fresh sound.
    assert_eq!(
        buffer(&shared),
        [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 4, 5, 6, 7]
    );
    assert_eq!(shared.ring.len(), 0);
    assert_eq!(stats(&shared), [4, 0, 0, 0, 0]);
}

#[test]
fn a_partial_frame_waits_for_the_next_dma_chunk() {
    let (shared, mut producer) = guest(32, 0);
    producer.write(&[1, 2, 3, 4, 5, 6]);
    assert_eq!(buffer(&shared), [1, 2, 3, 4, 0, 0, 0, 0]);
    producer.write(&[7, 8, 9, 10, 11, 12]);
    assert_eq!(buffer(&shared), [5, 6, 7, 8, 9, 10, 11, 12]);
}

#[test]
fn a_reset_plays_a_partial_frame_once_padded_with_silence() {
    let (shared, mut producer) = guest(32, 0);
    producer.write(&[1, 2, 3, 4, 5, 6]);
    producer.finish();
    producer.finish();
    producer.write(&[7, 8, 9, 10]);
    assert_eq!(buffer(&shared), [1, 2, 3, 4, 5, 6, 0, 0, 7, 8, 9, 10]);
}

#[test]
fn what_does_not_fit_is_dropped_in_whole_frames() {
    let (shared, mut producer) = guest(4, 0);
    producer.write(&[90, 91, 92, 93]);
    producer.write(&[1, 2]);
    producer.write(&[3, 4, 5]);
    assert_eq!(buffer(&shared), [90, 91, 92, 93]);
    producer.write(&[6, 7, 8]);
    assert_eq!(buffer(&shared), [5, 6, 7, 8]);
    assert_eq!(stats(&shared), [2, 1, 4, 0, 1]);
}

#[test]
fn another_format_is_dropped_and_ends_the_partial_frame() {
    let (shared, mut producer) = guest(32, 0);
    producer.write_pcm(&[1, 2], 48_000, 2, 16);
    producer.write_pcm(&[90, 91, 92], 44_100, 2, 16);
    producer.write_pcm(&[3, 4, 5, 6], 48_000, 2, 16);
    assert_eq!(buffer(&shared), [1, 2, 0, 0, 3, 4, 5, 6]);
    assert_eq!(stats(&shared), [2, 1, 3, 1, 0]);
}

/// Windows' stream: two 10 ms periods of 48 kHz stereo s16, running.
fn windows_stream() -> (Arc<Shared>, HdaController, FlatGuestRam) {
    const RAM: u64 = 0x1000_0000;
    let (shared, producer) = guest(RING_BYTES, PREFILL_BYTES);
    let mut ctrl = HdaController::with_pcm_output_path::<&Path>(None);
    let mut mem = FlatGuestRam::new(RAM, 0x10000);
    let (bdl, pcm) = (RAM + 0x1000, RAM + 0x2000);
    assert!(mem.write_bytes(pcm, &[0x5a; 3840]));
    for period in 0..2u64 {
        let mut descriptor = [0u8; 16];
        descriptor[..8].copy_from_slice(&(pcm + period * 1920).to_le_bytes());
        descriptor[8..12].copy_from_slice(&1920u32.to_le_bytes());
        assert!(mem.write_bytes(bdl + period * 16, &descriptor));
    }
    for (offset, size, value) in [
        (REG_GCTL, 4, 1),
        (REG_SD_BDPL, 4, bdl),
        (REG_SD_CBL, 4, 3840),
        (REG_SD_LVI, 2, 1),
        (REG_SD_FMT, 2, 0x0011),
    ] {
        ctrl.mmio_write(offset, size, value, &mut mem);
    }
    ctrl.set_pcm_sink(Some(Box::new(producer)));
    ctrl.mmio_write(REG_SD_CTL, 1, RUN, &mut mem);
    (shared, ctrl, mem)
}

#[test]
fn a_stop_on_an_empty_ring_re_primes_even_if_run_resumes_before_the_callback() {
    let (shared, mut ctrl, mut mem) = windows_stream();
    let callback = || buffer::<BUFFER_BYTES>(&shared) == [0x5a; BUFFER_BYTES];
    ctrl.poll_for_duration(&mut mem, Duration::from_millis(40));
    for _ in 0..PREFILL_BYTES / BUFFER_BYTES {
        assert!(callback());
    }
    // No callback sees RUN clear.
    ctrl.mmio_write(REG_SD_CTL, 1, 0, &mut mem);
    ctrl.mmio_write(REG_SD_CTL, 1, RUN, &mut mem);
    ctrl.poll_for_duration(&mut mem, Duration::from_millis(5));
    assert_eq!(buffer(&shared), [0; BUFFER_BYTES]);
    ctrl.poll_for_duration(&mut mem, Duration::from_millis(35));
    for _ in 0..PREFILL_BYTES / BUFFER_BYTES {
        assert!(callback());
    }
    assert!(shared.playback.record().contains(" gaps=0 "));
}

#[test]
fn a_restart_before_the_old_tail_plays_still_waits_for_fresh_pcm() {
    for tail_ms in [5, 10] {
        let (shared, mut ctrl, mut mem) = windows_stream();
        let poll = |ctrl: &mut HdaController, mem: &mut FlatGuestRam, ms| {
            ctrl.poll_for_duration(mem, Duration::from_millis(ms));
        };
        poll(&mut ctrl, &mut mem, 40 + tail_ms);
        for _ in 0..4 {
            assert!(buffer::<BUFFER_BYTES>(&shared) == [0x5a; BUFFER_BYTES]);
        }
        ctrl.mmio_write(REG_SD_CTL, 1, 0, &mut mem);
        ctrl.mmio_write(REG_SD_CTL, 1, RUN, &mut mem);
        poll(&mut ctrl, &mut mem, 5);
        let last = buffer::<BUFFER_BYTES>(&shared);
        let tail = BUFFER_BYTES * tail_ms as usize / 10;
        assert!(last[..tail].iter().all(|&b| b == 0x5a));
        assert!(last[tail..].iter().all(|&b| b == 0), "early restart");
        assert!(buffer::<BUFFER_BYTES>(&shared) == [0; BUFFER_BYTES]);
        poll(&mut ctrl, &mut mem, 35);
        for _ in 0..4 {
            assert!(buffer::<BUFFER_BYTES>(&shared) == [0x5a; BUFFER_BYTES]);
        }
        assert!(shared.playback.record().contains(" gaps=0 "));
    }
}

#[test]
fn a_guest_stop_after_a_vm_pause_starts_the_output_to_play_the_short_sound() {
    let (shared, mut ctrl, mut mem) = windows_stream();
    let start = Instant::now();
    let last_dma = start + Duration::from_millis(10);
    ctrl.poll(&mut mem, Some(start));
    ctrl.poll(&mut mem, Some(last_dma));
    assert_eq!(buffer(&shared), [0; BUFFER_BYTES], "below the prefill");

    // The pause stops HDA DMA without clearing RUN, and the output goes idle.
    let control = &shared.output;
    let mut watch = QueueWatch::new(control.writes(), last_dma);
    let resume = last_dma + IDLE_PAUSE;
    assert_eq!(watch.step(control.writes(), resume), Some(Step::Pause));
    control.set_paused(true);
    // Windows clears RUN before any more PCM could wake the output.
    ctrl.mmio_write(REG_SD_CTL, 1, 0, &mut mem);
    assert_eq!(watch.step(control.writes(), resume), Some(Step::Start));
    assert_eq!(buffer(&shared), [0x5a; BUFFER_BYTES]);
    let idle = resume + IDLE_PAUSE;
    assert_eq!(watch.step(control.writes(), idle), Some(Step::Pause));
    ctrl.mmio_write(REG_SD_CTL, 1, 1, &mut mem);
    assert_eq!(watch.step(control.writes(), idle), None, "an empty reset");
}

#[test]
fn an_empty_ring_stop_keeps_a_split_frame_until_run_resumes_or_a_reset_pads_it() {
    for reset in [false, true] {
        let (shared, mut producer) = guest(16, 8);
        producer.write(&[1, 2, 3, 4, 5, 6, 7, 8, 9, 10]);
        assert_eq!(buffer(&shared), [1, 2, 3, 4, 5, 6, 7, 8]);
        let before = shared.output.writes();
        producer.stream_stopped();
        assert_eq!(shared.output.writes(), before, "nothing to play yet");
        let expected = if reset {
            producer.stream_reset();
            assert_ne!(shared.output.writes(), before, "the reset wakes the output");
            assert_eq!(buffer(&shared), [9, 10, 0, 0, 0, 0, 0, 0]);
            producer.write(&[11, 12, 13, 14]);
            [11, 12, 13, 14]
        } else {
            producer.write(&[11, 12]);
            [9, 10, 11, 12]
        };
        assert_eq!(buffer(&shared), [0; 8], "one frame waits for the prefill");
        producer.stream_stopped();
        assert_eq!(buffer(&shared), expected);
    }
}

/// A 216 ms stall, which the controller caps at 100 ms, stays below the 120 ms high
/// water: every polled byte is played (acceptance A5).
#[test]
fn a_capped_poll_gap_drops_nothing_on_the_host() {
    let (shared, mut ctrl, mut mem) = windows_stream();
    let start = Instant::now();
    let at = |us: u64| start + Duration::from_micros(us);
    let (mut poll, mut callback) = (0, 100);
    while poll < 4_000_000 {
        if callback < poll {
            buffer::<BUFFER_BYTES>(&shared);
            callback += 10_000;
            continue;
        }
        if !(2_000_001..2_216_000).contains(&poll) {
            ctrl.poll(&mut mem, Some(at(poll)));
        }
        poll += 200;
    }
    let polls = ctrl.poll_record();
    assert!(
        polls.contains(" capped_polls=1 capped_lost_ms=116 "),
        "{polls}"
    );
    let stats = stats(&shared);
    assert!(stats[0] > 0);
    assert_eq!(stats[1..], [0; 4]);
}
