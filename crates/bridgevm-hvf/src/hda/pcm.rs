//! Where playback goes and captured audio comes from on the host.

use std::{
    fs::{File, OpenOptions},
    io::Write,
    path::Path,
};

/// Host destination for interleaved PCM, called under the platform lock by a
/// vCPU or the HDA service tick: return promptly, move blocking work elsewhere.
pub trait HdaPcmSink: Send {
    fn write_pcm(&mut self, samples: &[u8], rate: u32, channels: u8, bits: u8);

    /// Silence only this host output. Non-playback sinks (e.g. PCM files) do not support it.
    fn set_muted(&mut self, _muted: bool) -> bool {
        false
    }

    /// Playback level from 0 to 100 percent. Leave recording sinks at the original level.
    fn set_volume(&mut self, _percent: u8) -> bool {
        false
    }

    /// Guest stopped a running stream (RUN clear or reset), not a DMA error halt.
    fn stream_stopped(&mut self) {}

    /// Unlike `stream_stopped`, ends a PCM generation on every controller/stream
    /// reset (even with RUN clear) or effective stopped-stream format change.
    /// Resolve partial frames. RUN pause/resume and DMA faults do not trigger it.
    fn stream_reset(&mut self) {}
}

/// A host capture source for the HDA input stream (SD0). The controller asks
/// it for the next bytes of one continuous s16le stream in the guest's format
/// and writes silence wherever the source has none, so a source never blocks
/// and never has to align its reads to frames.
pub trait HdaPcmSource: Send {
    /// Fill `out` from its start with the next captured bytes in this format,
    /// and return how many it filled. Called under the platform lock.
    fn read_pcm(&mut self, out: &mut [u8], rate: u32, channels: u8, bits: u8) -> usize;

    /// The guest started its capture stream (RUN set).
    fn stream_started(&mut self) {}

    /// The guest stopped its capture stream: RUN clear, a stream or controller
    /// reset, or a DMA fault halt.
    fn stream_stopped(&mut self) {}
}

/// Raw PCM file sink used by `BRIDGEVM_HDA_PCM_OUT`.
pub struct FilePcmSink {
    pub(crate) file: Option<File>,
}

impl FilePcmSink {
    pub fn create<P: AsRef<Path>>(path: P) -> std::io::Result<Self> {
        let file = OpenOptions::new()
            .create(true)
            .truncate(true)
            .write(true)
            .open(path)?;
        Ok(Self { file: Some(file) })
    }
}

impl HdaPcmSink for FilePcmSink {
    fn write_pcm(&mut self, samples: &[u8], _rate: u32, _channels: u8, _bits: u8) {
        let Some(file) = self.file.as_mut() else {
            return;
        };
        if let Err(error) = file.write_all(samples) {
            eprintln!("hda: disabling PCM capture after write error: {error}");
            self.file = None;
        }
    }
}
