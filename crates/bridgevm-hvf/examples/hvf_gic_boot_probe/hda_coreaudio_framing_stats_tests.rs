//! Framing and loss counters, and A5 in the capped-gap case.

use super::super::hda_coreaudio_continuity::fill_and_record;
use super::super::hda_coreaudio_idle::{IdleGate, Step, IDLE_PAUSE};
use super::super::hda_coreaudio_prefill::PREFILL_BYTES;
use super::super::hda_coreaudio_producer::PcmProducer;
use super::super::{AUDIO_QUEUE_BUFFER_BYTES, RING_CAPACITY_BYTES};
use super::*;
use bridgevm_hvf::fwcfg::GuestMemoryMut;
use bridgevm_hvf::hda::{HdaController, HdaPcmSink, REG_GCTL, REG_SD_BDPL};
use bridgevm_hvf::hda::{REG_SD_CBL, REG_SD_CTL, REG_SD_FMT, REG_SD_LPIB, REG_SD_LVI};
use bridgevm_hvf::platform_virt::FlatGuestRam;
use std::path::Path;
use std::sync::atomic::{AtomicUsize, Ordering::Relaxed};
use std::sync::Arc;
use std::time::{Duration, Instant};

#[test]
fn rejected_format_ends_carry_without_counting_padding_as_guest_frame() {
    let shared = Shared::new(32, 0);
    let mut producer = PcmProducer::default();
    producer.write_format(&[1, 2], (48_000, 2, 16), &shared, 32);
    producer.write_format(&[90, 91, 92], (44_100, 2, 16), &shared, 32);
    producer.write_format(&[3, 4, 5, 6], (48_000, 2, 16), &shared, 32);
    let mut out = [0; 8];
    fill_and_record(&mut out, &shared);
    assert_eq!(out, [1, 2, 0, 0, 3, 4, 5, 6]);
    assert_eq!(shared.frames_rendered.load(Relaxed), 1);
    assert_eq!(shared.dropped_writes.load(Relaxed), 1);
    assert_eq!(shared.dropped_bytes.load(Relaxed), 3);
    assert_eq!(shared.format_drops.load(Relaxed), 1);
    assert_eq!(shared.ring_full_drops.load(Relaxed), 0);
}

#[test]
fn loss_counters_count_one_publication_batch_and_only_source_bytes() {
    let shared = Shared::new(4, 0);
    let mut producer = PcmProducer::default();
    producer.write(&[90; 4], &shared, 4);
    producer.write(&[1, 2], &shared, 4);
    producer.write(&[3, 4, 5, 6, 7, 8, 9], &shared, 4);
    producer.finish(&shared, 4);
    producer.finish(&shared, 4);
    assert_eq!(shared.frames_rendered.load(Relaxed), 1);
    assert_eq!(shared.dropped_writes.load(Relaxed), 2);
    assert_eq!(shared.dropped_bytes.load(Relaxed), 9);
    assert_eq!(shared.format_drops.load(Relaxed), 0);
    assert_eq!(shared.ring_full_drops.load(Relaxed), 2);
    assert!(shared.continuity.stream_idle());
}

#[test]
fn trimming_across_stream_resets_counts_only_source_bytes_and_complete_frames() {
    let shared = Shared::new(RING_CAPACITY_BYTES, PREFILL_BYTES);
    let mut producer = PcmProducer::default();
    for bytes in [1, 2, 3] {
        producer.write(&[1; 3][..bytes], &shared, RING_CAPACITY_BYTES);
        producer.finish(&shared, RING_CAPACITY_BYTES);
    }
    let burst = 12 * AUDIO_QUEUE_BUFFER_BYTES as usize;
    producer.write(&vec![2; burst], &shared, RING_CAPACITY_BYTES);
    let mut out = [0; AUDIO_QUEUE_BUFFER_BYTES as usize];
    fill_and_record(&mut out, &shared);
    assert_eq!(out, [2; AUDIO_QUEUE_BUFFER_BYTES as usize]);
    let lost = burst - PREFILL_BYTES + 6;
    assert_eq!(
        stats(&shared),
        [(PREFILL_BYTES / 4) as u64, 1, lost as u64, 0, 1]
    );
}

/// Numbered frames, 10 ms per step, through the live producer and callback
/// fill. Each stall skips that many callbacks while the guest keeps writing, as
/// when the Mac's output restarts; the stream then stops and the ring drains.
/// Returns the frames written and the frames delivered, in order.
fn play_through_stalls(shared: &Shared, stalls: &[u32]) -> (u32, Vec<u32>) {
    const FRAMES: u32 = AUDIO_QUEUE_BUFFER_BYTES / 4;
    let mut producer = PcmProducer::default();
    let (mut written, mut delivered) = (0u32, Vec::new());
    let mut callback = || {
        let mut buffer = vec![0u8; AUDIO_QUEUE_BUFFER_BYTES as usize];
        fill_and_record(&mut buffer, shared);
        let frames = buffer.chunks_exact(4);
        let frames = frames.map(|frame| u32::from_le_bytes(frame.try_into().unwrap()));
        // Frames count from 1: a zero frame is silence.
        delivered.extend(frames.filter(|&frame| frame != 0));
    };
    // Ten steady steps, which find 40 ms once primed, around every stall.
    let steady = [true; 10];
    let mut steps = steady.to_vec();
    for &stall in stalls {
        steps.extend((0..stall).map(|_| false));
        steps.extend(steady);
    }
    for plays in steps {
        let samples = written + 1..=written + FRAMES;
        let samples: Vec<u8> = samples.flat_map(u32::to_le_bytes).collect();
        producer.write(&samples, shared, RING_CAPACITY_BYTES);
        written += FRAMES;
        if plays {
            callback();
        }
    }
    shared.continuity.note_stream_stopped();
    while !shared.ring.is_empty() {
        callback();
    }
    (written, delivered)
}

/// frames_rendered, drops, dropped_bytes, format_drops and ring_full_drops, as
/// the stats record prints them.
fn stats(shared: &Shared) -> [u64; 5] {
    [
        &shared.frames_rendered,
        &shared.dropped_writes,
        &shared.dropped_bytes,
        &shared.format_drops,
        &shared.ring_full_drops,
    ]
    .map(|counter| counter.load(Relaxed))
}

#[test]
fn a_stall_that_only_reaches_the_high_water_delivers_every_frame() {
    let shared = Shared::new(RING_CAPACITY_BYTES, PREFILL_BYTES);
    // 40 ms buffered and 80 ms without a callback: 120 ms, which is kept.
    let (written, delivered) = play_through_stalls(&shared, &[8]);
    assert_eq!(delivered, (1..=written).collect::<Vec<_>>());
    assert_eq!(stats(&shared), [u64::from(written), 0, 0, 0, 0]);
}

/// The callback buffers around a trim are full, so the continuity record sees
/// no gap: only the drop counters can say that this audio never played.
#[test]
fn audio_trimmed_above_the_high_water_counts_as_dropped_not_rendered() {
    let shared = Shared::new(RING_CAPACITY_BYTES, PREFILL_BYTES);
    // 130 and 160 ms buffered, each cut back to 40 ms: 90 and 120 ms lost.
    let (written, delivered) = play_through_stalls(&shared, &[9, 12]);
    let skipped: Vec<u32> = delivered
        .windows(2)
        .map(|pair| pair[1] - pair[0] - 1)
        .filter(|&frames| frames != 0)
        .collect();
    assert_eq!(skipped, [90 * 48, 120 * 48]);
    let lost = written - delivered.len() as u32;
    assert_eq!(lost, 210 * 48);
    let continuity = shared.continuity.snapshot();
    assert_eq!((continuity.gaps, continuity.underrun_frames), (0, 0));
    // Every written frame is counted once, as rendered or as dropped.
    let (rendered, dropped_bytes) = (delivered.len() as u64, u64::from(lost) * 4);
    assert_eq!(stats(&shared), [rendered, 2, dropped_bytes, 0, 2]);
}

// A5 in the capped-gap case: "Guest PCM reaches the host CoreAudio ring with
// frames_rendered>0 AND drops==0". With the live producer and callback fill,
// a 216 ms mid-stream stall (which the controller caps at 100 ms) and then
// normal polls must deliver every polled byte to the ring. The capped poll's
// burst stays below the 120 ms high water; one at 70 ms trimmed part of it as
// ring-full drops.

/// The live sink's producer side on a shared ring, without an AudioQueue,
/// counting every byte the controller hands it.
struct Sink {
    producer: PcmProducer,
    shared: Arc<Shared>,
    written: Arc<AtomicUsize>,
}

impl HdaPcmSink for Sink {
    fn write_pcm(&mut self, samples: &[u8], rate: u32, channels: u8, bits: u8) {
        self.written.fetch_add(samples.len(), Relaxed);
        let format = (rate, channels, bits);
        let shared = &self.shared;
        self.producer
            .write_format(samples, format, shared, RING_CAPACITY_BYTES);
        shared.output.note_pcm();
    }

    fn stream_stopped(&mut self) {
        self.producer.stream_stopped(&self.shared);
    }

    fn stream_reset(&mut self) {
        self.producer.stream_reset(&self.shared);
    }
}

/// Two 1920-byte periods, 48 kHz stereo s16, running, as the Windows guest sets them up.
fn stream(sink: Sink) -> (HdaController, FlatGuestRam) {
    const RAM: u64 = 0x1000_0000;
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
    ctrl.set_pcm_sink(Some(Box::new(sink)));
    ctrl.mmio_write(REG_SD_CTL, 1, 1 << 1, &mut mem);
    (ctrl, mem)
}

#[test]
fn a_stop_on_an_empty_ring_re_primes_even_if_run_resumes_before_the_callback() {
    let shared = Arc::new(Shared::new(RING_CAPACITY_BYTES, PREFILL_BYTES));
    let (mut ctrl, mut mem) = stream(Sink {
        producer: PcmProducer::default(),
        shared: Arc::clone(&shared),
        written: Arc::default(),
    });
    const FULL: usize = AUDIO_QUEUE_BUFFER_BYTES as usize;
    let callback = || {
        let mut buffer = [0; FULL];
        fill_and_record(&mut buffer, &shared);
        buffer.iter().filter(|&&b| b == 0x5a).count()
    };
    ctrl.poll_for_duration(&mut mem, Duration::from_millis(40));
    for _ in 0..PREFILL_BYTES / FULL {
        assert_eq!(callback(), FULL);
    }
    assert!(shared.ring.is_empty());

    // The last callback drained while RUN was still set. No callback sees RUN clear.
    ctrl.mmio_write(REG_SD_CTL, 1, 0, &mut mem);
    ctrl.mmio_write(REG_SD_CTL, 1, 1 << 1, &mut mem);
    ctrl.poll_for_duration(&mut mem, Duration::from_millis(5));
    assert_eq!(shared.ring.len(), FULL / 2);
    let first = callback();
    ctrl.poll_for_duration(&mut mem, Duration::from_millis(35));
    // Wait for prefill, then render the whole sound without a silent half-buffer inside it.
    assert_eq!(
        [first, callback(), callback(), callback(), callback()],
        [0, FULL, FULL, FULL, FULL]
    );
    assert!(shared.ring.is_empty());
    assert_eq!(shared.continuity.snapshot().gaps, 0);
}

#[test]
fn a_guest_stop_after_vm_pause_restarts_output_to_flush_the_short_sound() {
    let shared = Arc::new(Shared::new(RING_CAPACITY_BYTES, PREFILL_BYTES));
    let (mut ctrl, mut mem) = stream(Sink {
        producer: PcmProducer::default(),
        shared: Arc::clone(&shared),
        written: Arc::default(),
    });
    let start = Instant::now();
    ctrl.poll(&mut mem, Some(start));
    let last_dma = start + Duration::from_millis(10);
    ctrl.poll(&mut mem, Some(last_dma));
    let mut buffer = [0; AUDIO_QUEUE_BUFFER_BYTES as usize];
    fill_and_record(&mut buffer, &shared);
    assert_eq!(buffer, [0; 1920], "below prefill while RUN is set");
    assert_eq!(shared.ring.len(), 1920);

    // VM pause quiesces HDA DMA without clearing RUN. The output goes idle.
    let control = &shared.output;
    let mut gate = IdleGate::new(control.writes(), last_dma);
    let resume = last_dma + IDLE_PAUSE;
    assert_eq!(gate.step(control.writes(), resume), Some(Step::Pause));
    control.set_paused(true);
    // VM time excludes the pause. The pre-run poll has no whole frame due,
    // then Windows clears RUN before any more PCM can wake the output.
    ctrl.poll(&mut mem, Some(last_dma + Duration::from_micros(1)));
    assert_eq!(gate.step(control.writes(), resume), None);
    ctrl.mmio_write(REG_SD_CTL, 1, 0, &mut mem);
    assert_eq!(ctrl.mmio_read(REG_SD_LPIB, 4), 1920);
    assert_eq!(gate.step(control.writes(), resume), Some(Step::Start));
    control.set_paused(false);
    fill_and_record(&mut buffer, &shared);
    assert_eq!(buffer, [0x5a; 1920]);
    assert!(shared.ring.is_empty());
    assert_eq!(shared.continuity.snapshot().stream_stops, 1);
    let idle = resume + IDLE_PAUSE;
    assert_eq!(gate.step(control.writes(), idle), Some(Step::Pause));
    control.set_paused(true);
    ctrl.mmio_write(REG_SD_CTL, 1, 1, &mut mem); // Empty reset must not restart output.
    assert_eq!(gate.step(control.writes(), idle), None);
}

#[test]
fn an_empty_ring_stop_keeps_a_split_frame_until_run_resumes_or_srst_pads_it() {
    for reset in [false, true] {
        let shared = Shared::new(16, 8);
        let mut producer = PcmProducer::default();
        let callback = || {
            let mut buffer = [0; 8];
            fill_and_record(&mut buffer, &shared);
            buffer
        };
        // Drain a primed stream, leaving only the next frame's left channel private.
        producer.write(&[1, 2, 3, 4, 5, 6, 7, 8, 9, 10], &shared, 16);
        assert_eq!(callback(), [1, 2, 3, 4, 5, 6, 7, 8]);
        producer.stream_stopped(&shared);
        assert!(shared.ring.is_empty());

        let expected = if reset {
            producer.stream_reset(&shared);
            assert_eq!(callback(), [9, 10, 0, 0, 0, 0, 0, 0]); // SRST drains the padded tail.
            producer.write(&[11, 12, 13, 14], &shared, 16);
            [11, 12, 13, 14]
        } else {
            // RUN resumes before any callback sees the stop.
            producer.write(&[11, 12], &shared, 16);
            [9, 10, 11, 12]
        };
        assert_eq!(callback(), [0; 8], "one frame waits for prefill");
        assert_eq!(shared.ring.len(), 4);
        producer.stream_stopped(&shared);
        let drained = callback();
        assert_eq!(drained[..4], expected);
        assert_eq!(drained[4..], [0; 4]);
        assert!(shared.ring.is_empty());
        assert_eq!(stats(&shared), [3, 0, 0, 0, 0]);
    }
}

#[test]
fn a_late_reset_wakes_output_only_after_publishing_the_partial_frame() {
    let shared = Shared::new(RING_CAPACITY_BYTES, PREFILL_BYTES);
    let mut producer = PcmProducer::default();
    producer.write(&[1, 2], &shared, RING_CAPACITY_BYTES);
    let control = &shared.output;
    let before = control.writes();
    control.set_paused(true);
    producer.stream_stopped(&shared);
    assert_eq!(control.writes(), before, "RUN pause keeps the tail private");
    producer.stream_reset(&shared);
    assert_ne!(control.writes(), before, "reset made the tail playable");
    control.set_paused(false);
    let mut out = [0; 4];
    fill_and_record(&mut out, &shared);
    assert_eq!(out, [1, 2, 0, 0]);
    assert_eq!(stats(&shared), [0; 5], "padding is not a guest frame");
}

/// One counter of the controller's `hda poll:` record.
fn poll_field(ctrl: &HdaController, name: &str) -> u64 {
    let records = ctrl.diagnostic_records();
    let record = records.iter().find(|r| r.starts_with("hda poll:")).unwrap();
    let key = format!("{name}=");
    let value = record.split(' ').find_map(|token| token.strip_prefix(&key));
    value.unwrap().parse().unwrap()
}

#[test]
fn a_capped_gap_delivers_every_polled_byte_to_the_ring_without_drops() {
    let shared = Arc::new(Shared::new(RING_CAPACITY_BYTES, PREFILL_BYTES));
    let written = Arc::new(AtomicUsize::new(0));
    let (mut ctrl, mut mem) = stream(Sink {
        producer: PcmProducer::default(),
        shared: Arc::clone(&shared),
        written: Arc::clone(&written),
    });
    // 0.2 ms polls for 4 s except one 216 ms stall at 2 s; a callback every 10 ms.
    let start = Instant::now();
    let (stall, end) = (
        start + Duration::from_secs(2),
        start + Duration::from_secs(4),
    );
    let resume = stall + Duration::from_millis(216);
    let mut buffer = vec![0u8; AUDIO_QUEUE_BUFFER_BYTES as usize];
    let (mut poll, mut callback) = (start, start + Duration::from_micros(100));
    while poll < end {
        if callback < poll {
            fill_and_record(&mut buffer, &shared);
            callback += Duration::from_millis(10);
            continue;
        }
        if poll <= stall || poll >= resume {
            ctrl.poll(&mut mem, Some(poll));
        }
        poll += Duration::from_micros(200);
    }
    let capped = (
        poll_field(&ctrl, "capped_polls"),
        poll_field(&ctrl, "capped_lost_ms"),
    );
    assert_eq!(capped, (1, 116), "the stall is one capped poll");
    drop(ctrl);
    // Every polled byte reached the ring, but for a partial frame the
    // producer still holds for the next write.
    let written = written.load(Relaxed);
    let rendered = shared.frames_rendered.load(Relaxed) as usize * 4;
    // drops, dropped_bytes, format_drops and ring_full_drops, as the stats
    // record prints them.
    let drops = [
        &shared.dropped_writes,
        &shared.dropped_bytes,
        &shared.format_drops,
        &shared.ring_full_drops,
    ]
    .map(|counter| counter.load(Relaxed));
    let private = written.checked_sub(rendered);
    assert!(
        rendered > 0 && matches!(private, Some(0..=3)),
        "written={written} rendered={rendered} drops={drops:?}"
    );
    assert_eq!(drops, [0; 4]);
}
