mod capture_dma;
mod codec_and_stream_format;
mod command_dma;
mod controller;
mod diagnostics;
mod layout;
mod pcm;
mod playback_dma;
mod playback_entry;
mod repeat_detector;
mod snapshot;
mod stream_activity;
mod stream_control;
mod wav_pcm_source;

use std::time::{Duration, Instant};

use crate::fwcfg::GuestMemoryMut;

pub(crate) use codec_and_stream_format::*;
pub use controller::*;
pub use diagnostics::HdaHostRecords;
pub use pcm::{FilePcmSink, HdaPcmSink, HdaPcmSource};
pub use stream_activity::HdaStreamActivity;
pub use wav_pcm_source::WavPcmSource;

#[cfg(test)]
mod snapshot_tests;
#[cfg(test)]
mod tests;
