//! Guest sound on the Mac's default output.
//!
//! An HDA poll hands PCM to `CoreAudioPcmSink` under the platform lock:
//!
//! - hda_coreaudio_producer.rs makes whole frames of it and puts them in the
//!   lock-free ring (hda_coreaudio_atomic_ring.rs);
//! - hda_coreaudio_playback.rs fills each 10 ms output buffer from the ring on
//!   CoreAudio's realtime thread, and counts the gaps;
//! - hda_coreaudio_output.rs owns the queue on a supervisor thread, which pauses,
//!   starts or replaces it when hda_coreaudio_watch.rs says so.
//!
//! Teardown prints the `hda CoreAudio` lifecycle, stats and continuity records.
//! The microphone (hda_microphone.rs) shares the ring and hda_audio_queue.rs.

use std::sync::Arc;

#[path = "hda_audio_queue.rs"]
mod hda_audio_queue;
#[path = "hda_coreaudio_atomic_ring.rs"]
mod hda_coreaudio_atomic_ring;
#[path = "hda_coreaudio_output.rs"]
mod hda_coreaudio_output;
#[path = "hda_coreaudio_playback.rs"]
mod hda_coreaudio_playback;
#[path = "hda_coreaudio_producer.rs"]
mod hda_coreaudio_producer;
#[path = "hda_coreaudio_stats.rs"]
mod hda_coreaudio_stats;
#[path = "hda_coreaudio_watch.rs"]
mod hda_coreaudio_watch;
#[path = "hda_microphone.rs"]
pub(crate) mod hda_microphone;

use bridgevm_hvf::hda::HdaPcmSink;
use hda_audio_queue::{FRAME_BYTES, SAMPLE_RATE};
use hda_coreaudio_output::Output;
use hda_coreaudio_playback::PREFILL_BYTES;
use hda_coreaudio_producer::PcmProducer;
use hda_coreaudio_stats::Shared;

/// Half a second.
const RING_BYTES: usize = SAMPLE_RATE as usize * FRAME_BYTES / 2;

pub struct CoreAudioPcmSink {
    producer: PcmProducer,
    output: Output,
    shared: Arc<Shared>,
}

impl CoreAudioPcmSink {
    pub fn new() -> Result<Self, String> {
        let shared = Arc::new(Shared::new(RING_BYTES, PREFILL_BYTES));
        Ok(Self {
            producer: PcmProducer::new(&shared),
            output: Output::start(&shared)?,
            shared,
        })
    }
}

impl HdaPcmSink for CoreAudioPcmSink {
    fn write_pcm(&mut self, samples: &[u8], rate: u32, channels: u8, bits: u8) {
        self.producer.write_pcm(samples, rate, channels, bits);
    }

    fn set_muted(&mut self, muted: bool) -> bool {
        self.producer.set_muted(muted)
    }

    fn set_volume(&mut self, percent: u8) -> bool {
        self.producer.set_volume(percent)
    }

    fn stream_stopped(&mut self) {
        self.producer.stream_stopped();
    }

    fn stream_reset(&mut self) {
        self.producer.stream_reset();
    }
}

impl Drop for CoreAudioPcmSink {
    fn drop(&mut self) {
        self.producer.finish();
        let statuses = self.output.close();
        for (operation, status) in ["stop", "dispose"].into_iter().zip(statuses) {
            println!(
                "hda CoreAudio lifecycle: operation={operation} osstatus={status} success={}",
                status == 0
            );
        }
        println!("{}", self.shared.stats_record(statuses));
        println!("{}", self.shared.playback.record());
    }
}

// Starting the CoreAudio sink. When the Mac's audio output cannot start, sound
// is off for this run and one plain line says so; the VM keeps running, and
// the guest's HDA device stays attached without a host sink.

/// Printed once the sink is installed.
pub(crate) const ENABLED: &str = "HDA CoreAudio output: s16le 48000 Hz stereo, enabled";

/// Open the sink and install it. On failure nothing is installed and the
/// error is the one line to print instead.
pub(crate) fn start_output<S>(
    open: impl FnOnce() -> Result<S, String>,
    install: impl FnOnce(S),
) -> Result<(), String> {
    let sink = open().map_err(|error| {
        // The app shows a notice for this line's start (HvfAudioNotice.outputOffPrefix).
        format!(
            "HDA CoreAudio output: off for this run, the Mac's audio output did not start \
             ({error}); the VM will run without sound. Restart it to try again."
        )
    })?;
    install(sink);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_output_that_cannot_start_turns_sound_off_in_one_line() {
        let mut installed = false;
        let result = start_output(
            || {
                Err::<(), _>(
                    "AudioQueueNewOutput failed with OSStatus -50 (0xffffffce)".to_string(),
                )
            },
            |()| installed = true,
        );
        assert!(
            !installed,
            "no sink is installed, so the HDA device plays to nothing"
        );
        let line = result.unwrap_err();
        assert_eq!(
            line,
            "HDA CoreAudio output: off for this run, the Mac's audio output did not start \
             (AudioQueueNewOutput failed with OSStatus -50 (0xffffffce)); the VM will run without \
             sound. Restart it to try again."
        );
        assert!(!line.contains('\n'));
    }

    #[test]
    fn an_output_that_starts_is_installed() {
        let mut installed = None;
        assert_eq!(
            start_output(|| Ok(7), |sink| installed = Some(sink)),
            Ok(())
        );
        assert_eq!(installed, Some(7));
    }
}
