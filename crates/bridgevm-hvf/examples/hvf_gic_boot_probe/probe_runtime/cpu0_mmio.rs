//! vCPU0 data aborts: decode the fault, dispatch MMIO under the platform
//! lock, then finish any device work outside the initial hold.

use super::{AfterExit, BootGeneration, PreparedDelivery, Probe};
use crate::*;
use bridgevm_hvf::nvme::NvmeIo;
use bridgevm_hvf::virtio_gpu::GpuCopy;

impl BootGeneration {
    /// A data abort: a framebuffer page's first write, or MMIO to a device.
    pub(super) unsafe fn on_data_abort(
        &mut self,
        probe: &mut Probe<'_>,
        esr: u64,
        ec: u64,
    ) -> Result<AfterExit, String> {
        let (vcpu, last_pc) = (probe.vcpu, self.last_pc);
        let ipa = (*probe.exit).exception.physical_address;
        if probe.guest_ram.host_ptr(ipa, 1).is_some()
            && crate::ramfb_dirty_watch::FB_WATCH.take_write_fault(ipa, esr)
        {
            return Ok(AfterExit::RunAgain);
        }
        let access = match DataAbort::decode(esr) {
            Ok(access) => access,
            Err(error) => {
                let ignored = ignore_reset_gpu_bar2_store(
                    vcpu,
                    last_pc,
                    &(*probe.exit).exception,
                    probe.guest_ram,
                    probe.platform,
                )
                .is_some();
                trace_isv0_data_abort(esr, last_pc, ipa, ignored);
                if ignored {
                    return Ok(AfterExit::Automation);
                }
                *probe.fatal_vcpu_run_error = true;
                return Err(error);
            }
        };
        let (size, srt, is_write) = (access.size, access.register, access.write);
        // srt=31 is WZR/XZR; never leak register-file slot 31 (PC) into MMIO.
        let op = if is_write {
            MmioOp::Write {
                size,
                value: mmio_store_value(vcpu, access),
            }
        } else {
            MmioOp::Read { size }
        };
        if let MmioOp::Write { value, .. } = op {
            if crate::gpu_queue_thread::kick_without_lock(ipa, value) {
                hv_vcpu_set_reg(vcpu, HV_REG_PC, last_pc.wrapping_add(4));
                return Ok(AfterExit::Automation);
            }
        }
        let trace_this_fwcfg = probe.config.trace_fwcfg
            && machine::FW_CFG.contains(ipa)
            && self.traces.fwcfg_trace_count < 512;
        if trace_this_fwcfg {
            self.traces.fwcfg_trace_count += 1;
            let fwcfg_trace_count = self.traces.fwcfg_trace_count;
            println!(
                "FWCFG[{fwcfg_trace_count:03}] pc={last_pc:#x} off={:#x} op={op:?}",
                ipa - machine::FW_CFG.base
            );
        }
        let (outcome, pending, nvme_io, gpu_copy) =
            self.dispatch_mmio(probe, ipa, esr, ec, srt, op);
        self.finish_mmio_work(probe, ipa, pending, nvme_io, gpu_copy)?;
        if trace_this_fwcfg {
            let fwcfg_trace_count = self.traces.fwcfg_trace_count;
            println!("FWCFG[{fwcfg_trace_count:03}] -> {outcome:?}");
        }
        match outcome {
            MmioOutcome::ReadValue(v) if !is_write => {
                write_mmio_read(vcpu, access, v);
            }
            MmioOutcome::ReadValue(_) | MmioOutcome::WriteAck => {}
            MmioOutcome::KnownUnimplemented(name) => {
                let traces = &mut self.traces;
                *traces.unimpl.entry(name).or_insert(0) += 1;
                if name == "gic-redist" {
                    traces.redist_lo = traces.redist_lo.min(ipa);
                    traces.redist_hi = traces.redist_hi.max(ipa);
                }
                write_mmio_read(vcpu, access, 0);
            }
            MmioOutcome::Unmapped => {
                *self.traces.unimpl.entry("<unmapped>").or_insert(0) += 1;
                write_mmio_read(vcpu, access, 0);
            }
        }
        hv_vcpu_set_reg(vcpu, HV_REG_PC, last_pc.wrapping_add(4));
        Ok(AfterExit::Automation)
    }

    /// The MMIO access under one platform hold: the device's outcome, its
    /// interrupt drain and any NVMe transfer or virtio-gpu copy it queued;
    /// then, unlocked, the PCIe, serial and per-device traces.
    unsafe fn dispatch_mmio(
        &mut self,
        probe: &mut Probe<'_>,
        ipa: u64,
        esr: u64,
        ec: u64,
        srt: u32,
        op: MmioOp,
    ) -> (
        MmioOutcome,
        PreparedDelivery,
        Option<NvmeIo>,
        Option<GpuCopy>,
    ) {
        let (last_pc, exits) = (self.last_pc, self.exits);
        let guest_ram = &mut *probe.guest_ram;
        let traces = &mut self.traces;
        let (outcome, pending, device, pcie_target, pcie_context, nvme_io, gpu_copy) = {
            let mut platform_guard = lock_platform(
                probe.platform,
                self.smp_trace.as_deref(),
                0,
                HoldSite::Mmio(ipa),
            );
            let platform = &mut *platform_guard;
            let device = machine::device_at(ipa).unwrap_or("<unmapped>");
            let pcie_target = match device {
                "pcie-mmio-32" => platform.pcie_mmio_target(ipa).map(PcieTraceTarget::Mmio),
                "pcie-pio" => platform.pcie_pio_target(ipa).map(PcieTraceTarget::Pio),
                _ => None,
            };
            let xhci_target = match pcie_target {
                Some(PcieTraceTarget::Mmio(target)) => Some(target),
                Some(PcieTraceTarget::Pio(_)) | None => None,
            };
            traces.recent_xhci.record_mmio(xhci_target, &op, guest_ram);
            platform.set_host_now(std::time::Instant::now());
            let (outcome, post_drain) = platform.on_mmio_with_post_drain(ipa, op, guest_ram);
            refresh_on_ecam_write(platform, ipa, matches!(op, MmioOp::Write { .. }));
            traces.recent_pcie_ecam.record_after_with_context(
                platform,
                guest_ram,
                PcieEcamAccess {
                    pc: last_pc,
                    ipa,
                    exit: exits,
                    esr,
                    ec,
                    srt,
                    op: &op,
                    outcome: &outcome,
                    #[cfg(test)]
                    owner_context: None,
                },
            );
            let pcie_context = targetless_xhci_trace_context(
                platform,
                guest_ram,
                device,
                ipa,
                pcie_target,
                &outcome,
            );
            let pending = self.drain_stats.prepare_pending_delivery_after_mmio(
                platform,
                guest_ram,
                self.drain_trace,
                DrainContext::data_abort(exits, last_pc),
                post_drain,
            );
            // SAFETY: the transfers run only on vCPU0's nvme_io_worker
            // (finish_mmio_work) or, if it cannot run them, in guest_ram.
            // Both views map ram_backing, which outlives the worker
            // (run_vm declares it after the backing) and is unmapped only
            // after every secondary vCPU thread, and so its worker, is
            // joined (shutdown_and_join).
            let nvme_io = platform.take_nvme_io();
            let gpu_copy = platform.take_virtio_gpu_copy();
            (
                outcome,
                pending,
                device,
                pcie_target,
                pcie_context,
                nvme_io,
                gpu_copy,
            )
        };
        traces
            .recent_pcie_mmio
            .record_with_context(PcieMmioEventInput {
                device,
                pc: last_pc,
                ipa,
                target: pcie_target,
                op: &op,
                outcome: &outcome,
                context: pcie_context,
            });
        traces
            .recent_pcie_pio
            .record(device, last_pc, ipa, pcie_target, &op, &outcome);
        if device == "uart" && matches!(op, MmioOp::Write { .. }) {
            self.automation.gate.mark_serial_output_dirty();
        }
        record_mmio_trace(&mut traces.mmio_traces, device, last_pc, ipa, op, &outcome);
        (outcome, pending, nvme_io, gpu_copy)
    }

    /// After the MMIO hold: its interrupt delivery, then the NVMe transfers
    /// and virtio-gpu copies it queued, each run unlocked and posted under a
    /// second hold.
    unsafe fn finish_mmio_work(
        &mut self,
        probe: &mut Probe<'_>,
        ipa: u64,
        pending: PreparedDelivery,
        nvme_io: Option<NvmeIo>,
        gpu_copy: Option<GpuCopy>,
    ) -> Result<(), String> {
        let platform = probe.platform;
        self.deliver(probe.fatal_vcpu_run_error, pending)?;
        // NVMe reads, writes and TRIM run on vCPU0's worker,
        // unlocked. Finished within NVME_IO_WAIT, this
        // exit's second hold posts them; otherwise the
        // drain FLUSH_DONE_HOOK asks for does.
        let nvme_io_worker = &mut *probe.nvme_io_worker;
        if nvme_io.is_some_and(|io| {
            nvme_io_worker.run(io, &*probe.guest_ram, bridgevm_hvf::nvme::NVME_IO_WAIT)
        }) {
            let pending = {
                let mut platform_guard =
                    lock_platform(platform, self.smp_trace.as_deref(), 0, HoldSite::Mmio(ipa));
                self.drain_stats.prepare_pending_delivery(
                    &mut platform_guard,
                    probe.guest_ram,
                    self.drain_trace,
                    DrainContext::data_abort(self.exits, self.last_pc),
                )
            };
            self.deliver(probe.fatal_vcpu_run_error, pending)?;
        }
        // A virtio-gpu 2D copy runs here, unlocked; the
        // second hold posts it (gpu_unlocked_copy.rs).
        let smp_trace = self.smp_trace.as_deref();
        if let Err(error) = self.drain_stats.run_gpu_copies(
            gpu_copy,
            || lock_platform(platform, smp_trace, 0, HoldSite::Mmio(ipa)),
            probe.guest_ram,
            self.drain_trace,
            DrainContext::data_abort(self.exits, self.last_pc),
        ) {
            return Err(error.stop_primary(probe.fatal_vcpu_run_error, &mut self.last_pc));
        }
        Ok(())
    }
}
