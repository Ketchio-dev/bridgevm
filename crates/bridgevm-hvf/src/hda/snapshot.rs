//! Checkpoint save and restore of the HDA controller.
//!
//! The host side (PCM sink and source, stream-activity handle, diagnostics) is
//! the new process's own. Times are VM time (vm_clock.rs): WALCLK's base is
//! saved as the time elapsed since it.

use super::*;
use crate::checkpoint::{StateReader, StateWriter};
use crate::vm_clock::active_now;
use std::time::Duration;

impl HdaController {
    pub fn snapshot_state(&self) -> Vec<u8> {
        let Self {
            gctl,
            wakeen,
            statests,
            intctl,
            wallclk_base,
            corb_base,
            corb_wp,
            corb_rp,
            corb_rp_reset,
            corb_ctl,
            corb_sts,
            corb_size,
            rirb_base,
            rirb_wp,
            rintcnt,
            rirb_ctl,
            rirb_sts,
            rirb_size,
            responses_since_irq,
            icoi,
            icii,
            icis,
            dp_base,
            stream,
            capture,
            // Both poll times restart at the first poll after restore, as after
            // a RUN rise: at most one poll interval of DMA time is dropped.
            capture_last_poll: _,
            capture_byte_time_remainder,
            capture_scratch: _,
            pcm_source: _,
            microphone,
            codec,
            last_poll: _,
            byte_time_remainder,
            pcm_sink: _,
            pcm_scratch: _,
            pcm_sink_overridden: _,
            interrupt_asserted,
            interrupt_pending,
            // Only decides whether the diagnostics count the message.
            interrupt_pending_beyond_capture: _,
            diagnostics: _,
            stream_activity: _,
        } = self;
        let mut out = StateWriter::new();
        out.write_u32(1);
        // The guest enumerated this layout, whatever the next launch asks for.
        out.write_bool(*microphone);
        out.write_u32(*gctl);
        out.write_u16(*wakeen);
        out.write_u16(*statests);
        out.write_u32(*intctl);
        out.write_bool(wallclk_base.is_some());
        let wallclk_elapsed =
            wallclk_base.map_or(Duration::ZERO, |base| active_now().duration_since(base));
        out.write_u64(wallclk_elapsed.as_nanos() as u64);

        out.write_u64(*corb_base);
        out.write_u16(*corb_wp);
        out.write_u16(*corb_rp);
        out.write_bool(*corb_rp_reset);
        out.write_u8(*corb_ctl);
        out.write_u8(*corb_sts);
        out.write_u8(*corb_size);

        out.write_u64(*rirb_base);
        out.write_u16(*rirb_wp);
        out.write_u16(*rintcnt);
        out.write_u8(*rirb_ctl);
        out.write_u8(*rirb_sts);
        out.write_u8(*rirb_size);
        out.write_u16(*responses_since_irq);

        out.write_u32(*icoi);
        out.write_u32(*icii);
        out.write_u16(*icis);
        out.write_u64(*dp_base);

        stream.write_to(&mut out);
        out.write_u64(*byte_time_remainder);
        capture.write_to(&mut out);
        out.write_u64(*capture_byte_time_remainder);
        codec.write_to(&mut out);
        out.write_u32(*interrupt_asserted);
        out.write_bool(*interrupt_pending);
        out.into_inner()
    }

    /// Install the host PCM sink and source first: a capture stream that was
    /// running starts the source here. A running stream also wakes the host
    /// service tick, so guest RAM and the GIC must be restored before the
    /// platform lock is released.
    pub fn restore_state(&mut self, data: &[u8]) {
        let mut input = StateReader::new(data);
        assert_eq!(input.read_u32(), 1, "unsupported HDA snapshot version");
        self.microphone = input.read_bool();
        self.gctl = input.read_u32();
        self.wakeen = input.read_u16();
        self.statests = input.read_u16();
        self.intctl = input.read_u32();
        let wallclk_runs = input.read_bool();
        let wallclk_elapsed = Duration::from_nanos(input.read_u64());
        let now = active_now();
        self.wallclk_base = wallclk_runs.then(|| now.checked_sub(wallclk_elapsed).unwrap_or(now));

        self.corb_base = input.read_u64();
        self.corb_wp = input.read_u16();
        self.corb_rp = input.read_u16();
        self.corb_rp_reset = input.read_bool();
        self.corb_ctl = input.read_u8();
        self.corb_sts = input.read_u8();
        self.corb_size = input.read_u8();

        self.rirb_base = input.read_u64();
        self.rirb_wp = input.read_u16();
        self.rintcnt = input.read_u16();
        self.rirb_ctl = input.read_u8();
        self.rirb_sts = input.read_u8();
        self.rirb_size = input.read_u8();
        self.responses_since_irq = input.read_u16();

        self.icoi = input.read_u32();
        self.icii = input.read_u32();
        self.icis = input.read_u16();
        self.dp_base = input.read_u64();

        self.stream = StreamDescriptor::read_from(&mut input);
        self.byte_time_remainder = input.read_u64();
        self.last_poll = None;
        self.capture = StreamDescriptor::read_from(&mut input);
        self.capture_byte_time_remainder = input.read_u64();
        self.capture_last_poll = None;
        self.codec = CodecState::read_from(&mut input);
        self.interrupt_asserted = input.read_u32();
        self.interrupt_pending = input.read_bool();
        self.interrupt_pending_beyond_capture = false;
        input.finish();

        if self.capture.ctl & SDCTL_RUN != 0 {
            if let Some(source) = self.pcm_source.as_mut() {
                source.stream_started();
            }
        }
        self.sync_stream_activity();
    }
}

impl StreamDescriptor {
    fn write_to(&self, out: &mut StateWriter) {
        let Self {
            ctl,
            sts,
            lpib,
            cbl,
            lvi,
            fmt,
            bdl,
            bdl_index,
            bdl_offset,
        } = self;
        out.write_u32(*ctl);
        out.write_u8(*sts);
        out.write_u32(*lpib);
        out.write_u32(*cbl);
        out.write_u16(*lvi);
        out.write_u16(*fmt);
        out.write_u64(*bdl);
        out.write_u16(*bdl_index);
        out.write_u32(*bdl_offset);
    }

    fn read_from(input: &mut StateReader) -> Self {
        Self {
            ctl: input.read_u32(),
            sts: input.read_u8(),
            lpib: input.read_u32(),
            cbl: input.read_u32(),
            lvi: input.read_u16(),
            fmt: input.read_u16(),
            bdl: input.read_u64(),
            bdl_index: input.read_u16(),
            bdl_offset: input.read_u32(),
        }
    }
}

impl CodecState {
    fn write_to(&self, out: &mut StateWriter) {
        let Self {
            converter_format,
            stream_channel,
            pin_ctl,
            power_state,
            connection_select,
            eapd,
            dac_amp_gain_mute,
            adc_format,
            adc_stream_channel,
            mic_pin_ctl,
        } = self;
        out.write_u16(*converter_format);
        out.write_u8(*stream_channel);
        out.write_u8(*pin_ctl);
        for state in power_state {
            out.write_u8(*state);
        }
        out.write_u8(*connection_select);
        out.write_u8(*eapd);
        for gain_mute in dac_amp_gain_mute {
            out.write_u8(*gain_mute);
        }
        out.write_u16(*adc_format);
        out.write_u8(*adc_stream_channel);
        out.write_u8(*mic_pin_ctl);
    }

    fn read_from(input: &mut StateReader) -> Self {
        Self {
            converter_format: input.read_u16(),
            stream_channel: input.read_u8(),
            pin_ctl: input.read_u8(),
            power_state: std::array::from_fn(|_| input.read_u8()),
            connection_select: input.read_u8(),
            eapd: input.read_u8(),
            dac_amp_gain_mute: std::array::from_fn(|_| input.read_u8()),
            adc_format: input.read_u16(),
            adc_stream_channel: input.read_u8(),
            mic_pin_ctl: input.read_u8(),
        }
    }
}
