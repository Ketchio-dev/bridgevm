//! Intel HDA polling, PCM sink installation, and its BAR handler.

use super::*;
use crate::fwcfg::GuestMemoryMut;
use crate::hda::{HdaController, HdaPcmSink, HdaPcmSource, HdaStreamActivity};
use crate::msix::MsixMessage;
use std::sync::Arc;
use std::time::Instant;

impl VirtPlatform {
    pub(crate) fn hda_access(
        &mut self,
        offset: u64,
        op: MmioOp,
        mem: &mut dyn GuestMemoryMut,
    ) -> MmioOutcome {
        let outcome = {
            let Some(hda) = self.hda.as_mut() else {
                return MmioOutcome::KnownUnimplemented("intel-hda");
            };
            match op {
                MmioOp::Read { size } => MmioOutcome::ReadValue(hda.mmio_read(offset, size)),
                MmioOp::Write { size, value } => {
                    hda.mmio_write(offset, size, value, mem);
                    MmioOutcome::WriteAck
                }
            }
        };
        self.flush_hda_pending_msi();
        outcome
    }

    /// Advance the host-clock-paced HDA playback stream and flush standard MSI raised
    /// by IOC or DMA errors into the platform's pending-message aggregation.
    pub fn poll_hda(&mut self, mem: &mut dyn GuestMemoryMut) {
        if let Some(hda) = self.hda.as_mut() {
            hda.poll(mem, self.host_now);
        }
        self.flush_hda_pending_msi();
    }

    /// Install or clear the host PCM sink for the optional HDA controller.
    pub fn set_hda_pcm_sink(&mut self, sink: Option<Box<dyn HdaPcmSink>>) {
        if let Some(hda) = self.hda.as_mut() {
            hda.set_pcm_sink(sink);
        }
    }

    /// Change only the installed host output, not the guest's codec or DMA.
    pub fn set_hda_output_muted(&mut self, muted: bool) -> bool {
        self.hda
            .as_mut()
            .and_then(|hda| hda.pcm_sink.as_mut())
            .is_some_and(|sink| sink.set_muted(muted))
    }

    pub fn set_hda_output_volume(&mut self, percent: u8) -> bool {
        self.hda
            .as_mut()
            .and_then(|hda| hda.pcm_sink.as_mut())
            .is_some_and(|sink| sink.set_volume(percent))
    }

    /// The launch-time microphone setting: without it the guest sees main's
    /// HDA device, with no input stream or microphone pin (hda/layout.rs).
    pub fn set_hda_microphone(&mut self, on: bool) {
        if let Some(hda) = self.hda.as_mut() {
            hda.set_microphone(on);
        }
    }

    /// Install or clear the host capture source for the HDA input stream; the
    /// guest records silence without one.
    pub fn set_hda_pcm_source(&mut self, source: Option<Box<dyn HdaPcmSource>>) {
        if let Some(hda) = self.hda.as_mut() {
            hda.set_pcm_source(source);
        }
    }

    /// The `hda poll:` record so far; it prints as the platform drops.
    pub fn hda_poll_record(&self) -> Option<String> {
        self.hda.as_ref().map(HdaController::poll_record)
    }

    /// The HDA stream-activity flag; `None` without HDA. Controller and
    /// platform resets keep the same handle.
    pub fn hda_stream_activity(&self) -> Option<Arc<HdaStreamActivity>> {
        self.hda.as_ref().map(HdaController::stream_activity)
    }

    /// A hint for the audio timer, without consuming data or raising an interrupt.
    pub fn hda_playback_ioc_near(
        &self,
        mem: &dyn GuestMemoryMut,
        within: std::time::Duration,
    ) -> bool {
        self.hda
            .as_ref()
            .is_some_and(|hda| hda.playback_ioc_near(mem, within))
    }

    /// Set the host time to `now`, advance HDA playback DMA to it, and take
    /// HDA's MSI when one became due with MSI enabled. Other devices' pending
    /// messages and SPI levels stay where they are, for the vCPU drains.
    pub fn poll_hda_taking_msi(
        &mut self,
        mem: &mut dyn GuestMemoryMut,
        now: Instant,
    ) -> Option<MsixMessage> {
        self.set_host_now(now);
        let config = self.pcie.hda_msi_config();
        let now = self.host_now;
        let hda = self.hda.as_mut()?;
        hda.poll(mem, now);
        let mut taken = Vec::new();
        hda.drain_pending_msi_into(config.enabled, config.address, config.data, &mut taken);
        taken.pop()
    }
}
