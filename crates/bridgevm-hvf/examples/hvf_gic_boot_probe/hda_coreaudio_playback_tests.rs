//! What the output callback plays and counts, fed by the real producer.

use super::super::hda_coreaudio_producer::PcmProducer;
use super::super::RING_BYTES;
use super::*;
use bridgevm_hvf::hda::HdaPcmSink;
use std::sync::Arc;

const FULL: usize = BUFFER_BYTES;
const HALF: usize = FULL / 2;
const FRAMES: u32 = (FULL / FRAME_BYTES) as u32;

fn guest(prefill: usize) -> (Arc<Shared>, PcmProducer) {
    let shared = Arc::new(Shared::new(RING_BYTES, prefill));
    let producer = PcmProducer::new(&shared);
    (shared, producer)
}

fn feed(producer: &mut PcmProducer, bytes: usize) {
    producer.write_pcm(&vec![0x5a; bytes], 48_000, 2, 16);
}

/// One callback; the bytes of guest PCM it played.
fn play(shared: &Shared) -> usize {
    let mut buffer = vec![0xeeu8; FULL];
    fill(&mut buffer, shared);
    let played = buffer.iter().take_while(|&&byte| byte == 0x5a).count();
    assert!(
        buffer[played..].iter().all(|&byte| byte == 0),
        "silence after it"
    );
    played
}

/// active, underruns, underrun frames, contended, gaps, longest gap, stops.
fn counts(playback: &Playback) -> Vec<u64> {
    let record = playback.record();
    let fields = record
        .split(' ')
        .skip(3)
        .map(|f| f.split_once('=').unwrap());
    fields
        .take(7)
        .map(|(_, value)| value.parse().unwrap())
        .collect()
}

fn gaps(shared: &Shared) -> u64 {
    counts(&shared.playback)[4]
}

#[test]
fn mute_consumes_real_pcm_only_on_this_output_and_unmute_plays_fresh_sound() {
    let (shared, mut producer) = guest(FULL);
    let (other, mut other_producer) = guest(FULL);
    feed(&mut producer, FULL);
    assert_eq!(play(&shared), FULL, "audible by default");

    feed(&mut producer, FULL);
    assert!(producer.set_muted(true));
    feed(&mut producer, FULL);
    feed(&mut other_producer, FULL);
    assert_eq!(play(&shared), 0, "already buffered");
    assert_eq!(shared.ring.len(), FULL);
    assert_eq!(play(&other), FULL);
    assert_eq!(play(&shared), 0, "written while muted");
    assert_eq!(shared.ring.len(), 0);

    assert!(producer.set_muted(false));
    feed(&mut producer, FULL);
    assert_eq!(play(&shared), FULL);
    assert_eq!(counts(&shared.playback)[..3], [4, 0, 0]);
}

#[test]
fn a_quieter_vm_scales_both_channels_and_mute_keeps_its_level() {
    let (shared, mut output) = guest(FULL);
    let frame = [0x00, 0x80, 0xff, 0x7f]; // -32768 left, 32767 right
    let pcm = frame.repeat(FULL / FRAME_BYTES);
    let mut buffer = [0; FULL];
    output.write_pcm(&pcm, 48_000, 2, 16);
    assert!(output.set_volume(50));
    assert!(!output.set_volume(101));
    fill(&mut buffer, &shared);
    assert_eq!(
        buffer[..],
        [0x00, 0xc0, 0xff, 0x3f].repeat(FULL / FRAME_BYTES)
    );

    assert!(output.set_muted(true));
    assert!(output.set_volume(25));
    feed(&mut output, FULL);
    assert_eq!(play(&shared), 0);
    assert!(output.set_muted(false));
    output.write_pcm(&pcm, 48_000, 2, 16);
    fill(&mut buffer, &shared);
    assert_eq!(
        buffer[..],
        [0x00, 0xe0, 0xff, 0x1f].repeat(FULL / FRAME_BYTES)
    );

    assert!(output.set_volume(0));
    feed(&mut output, FULL);
    assert!(output.set_volume(100));
    feed(&mut output, FULL);
    assert_eq!(play(&shared), 0, "nothing queued at zero volume comes back");
    assert_eq!(play(&shared), FULL);
    assert_eq!(gaps(&shared), 0);
}

#[test]
fn playback_waits_for_the_reserve_which_then_covers_a_stall() {
    let (shared, mut producer) = guest(PREFILL_BYTES);
    feed(&mut producer, PREFILL_BYTES - 4);
    assert_eq!((play(&shared), play(&shared)), (0, 0));
    feed(&mut producer, 4);
    for _ in 0..PREFILL_BYTES / FULL {
        assert_eq!(play(&shared), FULL);
    }
    feed(&mut producer, FULL);
    assert_eq!(play(&shared), FULL);
    assert_eq!(gaps(&shared), 0, "start silence is not a gap");
}

/// A VM pause drains the ring with RUN still set, and no paused time is played later.
#[test]
fn a_stream_that_ran_dry_gets_its_whole_reserve_back() {
    let (shared, mut producer) = guest(PREFILL_BYTES);
    feed(&mut producer, PREFILL_BYTES);
    for _ in 0..PREFILL_BYTES / FULL + 1 {
        play(&shared);
    }
    for _ in 0..8 {
        feed(&mut producer, FULL);
        play(&shared);
    }
    for stalled in 0..3 {
        assert_eq!(play(&shared), FULL, "stalled callback {stalled}");
    }
}

/// An output clock faster than the Mac's eats the reserve. The 1000 ppm here only keeps the
/// run short: 40 ms of reserve last 40 s.
#[test]
fn a_fast_output_clock_costs_a_rare_pause_not_repeated_clicks() {
    let (shared, mut producer) = guest(PREFILL_BYTES);
    let mut callback_us = 0;
    for tick in 0..100 * 200 {
        // Each 5 ms tick runs 0 to 4 ms late.
        let tick_us = tick * 5_000 + tick * 7 % 5 * 1_000;
        while callback_us < tick_us {
            play(&shared);
            callback_us += 9_990;
        }
        feed(&mut producer, HALF);
    }
    let gaps = gaps(&shared);
    assert!((1..=3).contains(&gaps), "{gaps} gaps in 100 s");
}

#[test]
fn a_stopped_stream_plays_what_it_left_and_the_next_sound_primes_again() {
    // Also when the first sound ends exactly on a buffer boundary.
    for left in [HALF, FULL, 2 * FULL] {
        let (shared, mut producer) = guest(PREFILL_BYTES);
        feed(&mut producer, left);
        assert_eq!(play(&shared), 0);
        producer.stream_stopped();
        for _ in 0..left.div_ceil(FULL) {
            assert_eq!(play(&shared), left.min(FULL));
        }
        feed(&mut producer, HALF);
        assert_eq!(play(&shared), 0, "the next sound waits for the reserve");
        feed(&mut producer, PREFILL_BYTES - HALF);
        for _ in 0..PREFILL_BYTES / FULL {
            assert_eq!(play(&shared), FULL);
        }
        assert_eq!(gaps(&shared), 0);
    }
}

/// Numbered frames, 10 ms per step. Each stall skips that many callbacks while the guest
/// keeps writing, as when the Mac's output restarts; the frames skipped at each trim.
fn trimmed_by(stalls: &[usize]) -> (Arc<Shared>, u32, Vec<u32>) {
    let (shared, mut producer) = guest(PREFILL_BYTES);
    let (mut written, mut delivered) = (0u32, Vec::new());
    let mut callback = || {
        let mut buffer = vec![0u8; FULL];
        fill(&mut buffer, &shared);
        let frames = buffer.chunks_exact(4);
        let frames = frames.map(|frame| u32::from_le_bytes(frame.try_into().unwrap()));
        delivered.extend(frames.filter(|&frame| frame != 0));
    };
    // Ten steady steps, which find 40 ms once primed, around every stall.
    let mut steps = vec![true; 10];
    for &stall in stalls {
        steps.extend(vec![false; stall]);
        steps.extend([true; 10]);
    }
    for plays in steps {
        let samples = written + 1..=written + FRAMES;
        let samples: Vec<u8> = samples.flat_map(u32::to_le_bytes).collect();
        producer.write_pcm(&samples, 48_000, 2, 16);
        written += FRAMES;
        if plays {
            callback();
        }
    }
    producer.stream_stopped();
    while shared.ring.len() != 0 {
        callback();
    }
    let skipped = delivered.windows(2).map(|pair| pair[1] - pair[0] - 1);
    let skipped = skipped.filter(|&frames| frames != 0).collect();
    (shared, written, skipped)
}

#[test]
fn a_delay_above_the_high_water_drops_the_oldest_audio_and_says_so() {
    // 40 ms buffered and 80 ms without a callback: 120 ms, which is kept.
    let (shared, written, skipped) = trimmed_by(&[8]);
    assert!(skipped.is_empty());
    let kept = format!(" frames_rendered={written} drops=0 dropped_bytes=0 ");
    assert!(shared.stats_record([0, 0]).contains(&kept));
    // 130 and 160 ms, each cut back to 40 ms. The buffers around a trim are full, so
    // only the drop counters can say that this audio never played.
    let (shared, written, skipped) = trimmed_by(&[9, 12]);
    assert_eq!(skipped, [90 * 48, 120 * 48]);
    assert_eq!(gaps(&shared), 0);
    let lost = 210 * 48;
    let cut = format!(
        " frames_rendered={} drops=2 dropped_bytes={} format_drops=0 ring_full_drops=2 ",
        written - lost,
        lost * 4
    );
    assert!(shared.stats_record([0, 0]).contains(&cut));
}

#[test]
fn silence_counts_as_a_gap_only_between_pcm_of_one_span() {
    const LAST: bool = true;
    for (callbacks, expected) in [
        // Silence before the first PCM.
        (&[(0, LAST), (0, false)][..], [0; 6]),
        (
            &[(0, LAST), (FULL, false), (FULL, false)],
            [2, 0, 0, 0, 0, 0],
        ),
        (
            &[(FULL, false), (HALF, false), (FULL, false)],
            [3, 1, 240, 0, 1, 240],
        ),
        // Empty callbacks extend one gap.
        (
            &[(FULL, false), (HALF, false), (0, false), (FULL, false)],
            [4, 2, 720, 0, 1, 720],
        ),
        // The half buffer's PCM ends the first gap; its own tail opens another.
        (
            &[(FULL, false), (0, false), (HALF, false), (FULL, false)],
            [4, 2, 720, 0, 2, 480],
        ),
        // Trailing silence.
        (
            &[(FULL, false), (HALF, false), (0, false)],
            [2, 0, 0, 0, 0, 0],
        ),
        // A gap before a stopped stream's last buffer is real; the next sound's start
        // silence isn't.
        (
            &[
                (FULL, false),
                (0, false),
                (HALF, LAST),
                (0, false),
                (FULL, false),
            ],
            [4, 1, 480, 0, 1, 480],
        ),
        // A partial frame of silence is one silent frame.
        (
            &[(FULL, false), (FULL - 2, false), (FULL, false)],
            [3, 1, 1, 0, 1, 1],
        ),
    ] {
        let playback = Playback::new(0);
        for &(pcm, last) in callbacks {
            playback.count(pcm, FULL, last, false);
        }
        assert_eq!(counts(&playback)[..6], expected, "{callbacks:?}");
    }
}

#[test]
fn a_callback_never_waits_for_another_and_counts_its_silence() {
    let (shared, mut producer) = guest(0);
    feed(&mut producer, 3 * FULL);
    play(&shared);
    {
        let _other = shared.ring.try_consumer().unwrap();
        assert_eq!(play(&shared), 0);
    }
    play(&shared);
    producer.stream_stopped();
    assert_eq!(
        shared.playback.record(),
        "hda CoreAudio continuity: active_callbacks=3 underrun_callbacks=1 underrun_frames=480 \
         contention_callbacks=1 gaps=1 max_gap_frames=480 stream_stops=1 callback_frames=480"
    );
}
