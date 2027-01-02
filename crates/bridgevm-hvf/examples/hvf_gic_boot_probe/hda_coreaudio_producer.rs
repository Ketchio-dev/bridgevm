//! The guest's half of playback: HDA DMA chunks become whole stereo frames in the
//! ring. Called under the platform lock, so it only copies and raises flags.

use std::sync::atomic::Ordering::Relaxed;
use std::sync::Arc;

use super::hda_audio_queue::{BITS_PER_CHANNEL, CHANNELS, FRAME_BYTES, SAMPLE_RATE};
use super::hda_coreaudio_stats::Shared;
use bridgevm_hvf::hda::HdaPcmSink;

pub(super) struct PcmProducer {
    shared: Arc<Shared>,
    muted: bool,
    volume: u8,
    /// The start of a frame that a DMA chunk split; the callback never sees it.
    partial: [u8; FRAME_BYTES],
    len: usize,
}

impl PcmProducer {
    pub(super) fn new(shared: &Arc<Shared>) -> Self {
        Self {
            shared: Arc::clone(shared),
            muted: false,
            volume: 100,
            partial: [0; FRAME_BYTES],
            len: 0,
        }
    }

    fn update_volume(&self) {
        // A split frame that began in silence must not play its old half.
        let next_frame = self.shared.ring.write_position() as u64 + u64::from(self.len != 0);
        let percent = if self.muted { 0 } else { self.volume };
        self.shared.playback.set_volume(percent, next_frame);
    }

    /// Whole frames that do not fit are dropped together, so the channels of what
    /// follows never swap.
    fn write(&mut self, samples: &[u8]) {
        let complete = (self.len + samples.len()) / FRAME_BYTES * FRAME_BYTES;
        let used = complete.saturating_sub(self.len);
        if complete > 0 {
            self.publish(&samples[..used]);
        }
        let rest = &samples[used..];
        self.partial[self.len..self.len + rest.len()].copy_from_slice(rest);
        self.len += rest.len();
    }

    /// The partial frame and `samples`, together whole frames.
    fn publish(&mut self, samples: &[u8]) {
        let shared = &self.shared;
        let bytes = self.len + samples.len();
        if shared.ring.publish(&self.partial[..self.len], samples) {
            let frames = (bytes / FRAME_BYTES) as u64;
            shared.frames_rendered.fetch_add(frames, Relaxed);
        } else {
            shared.record_ring_full_drop(bytes);
        }
        self.len = 0;
    }

    /// End a PCM generation: a partial frame plays, padded with silence.
    pub(super) fn finish(&mut self) {
        if self.len > 0 {
            self.publish(&[0; FRAME_BYTES][self.len..]);
        }
        self.shared
            .playback
            .note_stream_ended(self.shared.ring.write_position());
    }

    /// Let what is buffered play out. A VM pause can have paused the output with
    /// PCM below the prefill, and no further write may come to start it.
    fn request_drain(&self) {
        if self.shared.ring.len() != 0 {
            self.shared.output.note_pcm();
        }
    }
}

impl HdaPcmSink for PcmProducer {
    fn write_pcm(&mut self, samples: &[u8], rate: u32, channels: u8, bits: u8) {
        if samples.is_empty() {
            return;
        }
        if (rate, channels, bits) == (SAMPLE_RATE, CHANNELS, BITS_PER_CHANNEL) {
            self.write(samples);
        } else {
            self.finish();
            self.shared.record_format_drop(samples.len());
        }
        self.shared.output.note_pcm();
        // The supervisor's lines, printed here so none follows the report footer.
        for line in self.shared.output.take_notices() {
            eprintln!("{line}");
        }
    }

    fn set_muted(&mut self, muted: bool) -> bool {
        self.muted = muted;
        self.update_volume();
        true
    }

    fn set_volume(&mut self, percent: u8) -> bool {
        if percent > 100 {
            return false;
        }
        self.volume = percent;
        self.update_volume();
        true
    }

    /// RUN clear. It may resume at the saved cursor, so a partial frame stays.
    fn stream_stopped(&mut self) {
        self.shared
            .playback
            .note_stream_ended(self.shared.ring.write_position());
        self.shared.playback.note_stream_stop();
        self.request_drain();
    }

    fn stream_reset(&mut self) {
        self.finish();
        self.request_drain();
    }
}

#[cfg(test)]
#[path = "hda_coreaudio_producer_tests.rs"]
mod tests;
