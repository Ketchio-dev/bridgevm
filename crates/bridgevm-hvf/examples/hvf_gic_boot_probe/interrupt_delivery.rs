//! Poll the devices under the platform lock, then deliver their interrupts:
//! SPI levels at once, MSI-X after the lock is released.
//!
//! A device queues each interrupt once, so one the GIC refused is lost: the
//! run stops there instead of letting the guest wait for it.

use crate::*;

/// Where a drain ran, for the message of a delivery that failed.
#[derive(Clone, Copy)]
pub(crate) struct DrainContext {
    location: &'static str,
    exit: u64,
    pc: u64,
}

impl DrainContext {
    pub(crate) const fn pre_run(exit: u64, pc: u64) -> Self {
        Self {
            location: "pre-run",
            exit,
            pc,
        }
    }
    pub(crate) const fn data_abort(exit: u64, pc: u64) -> Self {
        Self {
            location: "data-abort",
            exit,
            pc,
        }
    }
}

/// The GIC refused an interrupt: the stop reason.
pub(crate) type DeliveryError = String;

/// One vCPU's interrupt drains, with their scratch buffers.
#[derive(Default)]
pub(crate) struct InterruptDrain {
    msix: Vec<MsixMessage>,
    spi: Vec<(u32, bool)>,
}

impl InterruptDrain {
    /// Under the platform lock. [`Self::finish`] sends the MSI-X it leaves.
    pub(crate) fn prepare(
        &mut self,
        platform: &mut VirtPlatform,
        mem: &mut dyn GuestMemoryMut,
        context: DrainContext,
    ) -> Result<(), DeliveryError> {
        self.prepare_after_mmio(platform, mem, context, MmioPostDrain::NONE)
    }

    pub(crate) fn prepare_after_mmio(
        &mut self,
        platform: &mut VirtPlatform,
        mem: &mut dyn GuestMemoryMut,
        context: DrainContext,
        post_drain: MmioPostDrain,
    ) -> Result<(), DeliveryError> {
        // The platform holds no clock of its own; HID report pacing needs one.
        platform.set_host_now(Instant::now());
        if !post_drain.xhci_setup_input_attempted() {
            platform.drain_xhci_setup_input_reports(mem);
        }
        platform.drain_xhci_pointer_input_reports(mem);
        platform.poll_virtio_net(mem);
        platform.poll_nvme_flushes(mem);
        platform.poll_virtio_console(mem);
        platform.poll_virtio_gpu_fences(mem);
        platform.poll_hda(mem);
        self.spi.clear();
        platform.drain_pending_spi_levels_into(&mut self.spi);
        deliver_spis(&self.spi, context, set_spi)?;
        debug_assert!(self.msix.is_empty());
        platform.drain_pending_msix_into(&mut self.msix);
        Ok(())
    }

    /// Without the platform lock: send the MSI-X `prepare` took.
    pub(crate) fn finish(&mut self, context: DrainContext) -> Result<(), DeliveryError> {
        let sent = deliver_msix(&self.msix, context, send_msix);
        self.msix.clear();
        sent
    }
}

fn deliver_spis(
    levels: &[(u32, bool)],
    context: DrainContext,
    mut set: impl FnMut(u32, bool) -> HvReturn,
) -> Result<(), DeliveryError> {
    for &(intid, level) in levels {
        let status = set(intid, level);
        if status != 0 {
            let DrainContext { location, exit, pc } = context;
            return Err(format!(
                "SPI delivery failed: intid={intid} level={level} status={status:#x} location={location} exit={exit} pc={pc:#x}"
            ));
        }
    }
    Ok(())
}

fn deliver_msix(
    messages: &[MsixMessage],
    context: DrainContext,
    mut send: impl FnMut(MsixMessage) -> HvReturn,
) -> Result<(), DeliveryError> {
    for &message in messages {
        let status = send(message);
        if status != 0 {
            let DrainContext { location, exit, pc } = context;
            return Err(format!(
                "MSI-X delivery failed: vector={} address={:#x} data={:#x} status={status:#x} location={location} exit={exit} pc={pc:#x}",
                message.vector, message.address, message.data
            ));
        }
    }
    Ok(())
}

fn set_spi(intid: u32, level: bool) -> HvReturn {
    // SAFETY: Category 8 - plain values; the in-kernel GIC lives with the VM.
    let status = unsafe { hv_gic_set_spi(intid, level) };
    if trace_enabled(&TRACE_SPI, "BRIDGEVM_TRACE_SPI") {
        println!("SPI intid {intid} level={level} status {status:#x}");
    }
    status
}

/// Send one MSI; 0 is success.
pub(crate) fn send_msix(message: MsixMessage) -> HvReturn {
    // SAFETY: Category 8 - plain values; the in-kernel GIC lives with the VM.
    let status = unsafe { hv_gic_send_msi(message.address, message.data) };
    if trace_enabled(&TRACE_MSIX, "BRIDGEVM_TRACE_MSIX") {
        println!(
            "MSIX vector {} -> addr {:#x} intid {} status {status:#x}",
            message.vector, message.address, message.data
        );
    }
    status
}

/// The installed-boot runner's --trace-irq.
static TRACE_MSIX: OnceLock<bool> = OnceLock::new();
static TRACE_SPI: OnceLock<bool> = OnceLock::new();

fn trace_enabled(trace: &OnceLock<bool>, env: &str) -> bool {
    *trace.get_or_init(|| env_flag(env))
}

#[cfg(test)]
mod tests {
    use super::*;

    const FAILED: HvReturn = 0xfae9_4001u32 as i32;

    #[test]
    fn a_refused_spi_stops_the_batch_and_names_itself() {
        let levels = [(43, true), (44, true), (43, false)];
        let mut calls = Vec::new();
        let error = deliver_spis(&levels, DrainContext::pre_run(7, 0x1234), |intid, level| {
            calls.push((intid, level));
            if intid == 44 { FAILED } else { 0 }
        })
        .unwrap_err();
        assert_eq!(calls, levels[..2]);
        assert_eq!(
            error,
            "SPI delivery failed: intid=44 level=true status=0xfae94001 location=pre-run exit=7 pc=0x1234"
        );
    }

    #[test]
    fn a_refused_msi_stops_the_batch_and_names_itself() {
        let message = |vector| MsixMessage {
            vector,
            address: 0x0808_0040,
            data: 0x80 + u32::from(vector),
        };
        let messages = [message(0), message(1), message(2)];
        let mut calls = Vec::new();
        let error = deliver_msix(&messages, DrainContext::data_abort(7, 0x1234), |message| {
            calls.push(message);
            if message.vector == 1 { FAILED } else { 0 }
        })
        .unwrap_err();
        assert_eq!(calls, messages[..2]);
        assert_eq!(
            error,
            "MSI-X delivery failed: vector=1 address=0x8080040 data=0x81 status=0xfae94001 location=data-abort exit=7 pc=0x1234"
        );
    }
}
