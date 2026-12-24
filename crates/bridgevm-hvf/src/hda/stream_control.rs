//! Playback stream control and pause/resume semantics.

use super::*;

impl HdaController {
    pub(crate) fn write_stream_ctl(&mut self, next: u32) {
        let was_running = self.stream.ctl & SDCTL_RUN != 0;
        if next & SDCTL_SRST != 0 {
            let format = self.stream.fmt;
            let bdl = self.stream.bdl;
            let cbl = self.stream.cbl;
            let lvi = self.stream.lvi;
            self.stream = StreamDescriptor {
                ctl: SDCTL_SRST,
                fmt: format,
                bdl,
                cbl,
                lvi,
                ..StreamDescriptor::default()
            };
            self.last_poll = None;
            self.byte_time_remainder = 0;
            self.sync_stream_activity();
            self.notify_stream_stopped(was_running);
            self.notify_stream_reset();
            return;
        }
        self.stream.ctl = next & !SDCTL_SRST;
        let running = self.stream.ctl & SDCTL_RUN != 0;
        if running && !was_running {
            // RUN resumes DMA without acknowledging status or resetting the cursor.
            self.last_poll = None;
            self.byte_time_remainder = 0;
            self.sync_stream_activity();
        } else if !running {
            self.last_poll = None;
            self.sync_stream_activity();
            self.notify_stream_stopped(was_running);
        }
    }

    pub(crate) fn controller_reset(&mut self) {
        self.notify_stream_stopped(self.stream.ctl & SDCTL_RUN != 0);
        self.notify_stream_reset();
        let pcm_sink = self.pcm_sink.take();
        let pcm_sink_overridden = self.pcm_sink_overridden;
        self.replace_keeping_diagnostics(Self::with_pcm_output_path::<&std::path::Path>(None));
        self.pcm_sink = pcm_sink;
        self.pcm_sink_overridden = pcm_sink_overridden;
    }

    pub(crate) fn write_stream_format(&mut self, next: u16) {
        let format = next & 0x7fff;
        if self.stream.ctl & SDCTL_RUN == 0 && self.stream.fmt != format {
            self.stream.fmt = format;
            self.notify_stream_reset();
        }
    }

    pub(crate) fn notify_stream_stopped(&mut self, was_running: bool) {
        if let (true, Some(sink)) = (was_running, self.pcm_sink.as_mut()) {
            sink.stream_stopped();
        }
    }

    pub(crate) fn notify_stream_reset(&mut self) {
        if let Some(sink) = self.pcm_sink.as_mut() {
            sink.stream_reset();
        }
    }
}
