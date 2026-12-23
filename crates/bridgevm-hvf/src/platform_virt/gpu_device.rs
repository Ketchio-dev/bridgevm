//! virtio-gpu runtime: scanout and resolution API, fence and vblank polling, BAR handlers.

use super::*;
use crate::display_fb::DisplayFramebuffer;
use crate::fwcfg::GuestMemoryMut;
use crate::machine::PCIE_MMIO_64_PREFETCH;
use crate::mmio_data_abort::{q_store_pair_fault_ipa, Q_STORE_PAIR_BYTES};
use crate::msix::MsixMessage;
use crate::virtio_gpu::GpuCopy;
use crate::virtio_gpu::VblankWakeState;
use crate::virtio_gpu::VirtioGpuQueueWake;
use crate::virtio_gpu::VirtioGpuResult;
use crate::virtio_gpu::VirtioGpuScanout;
use crate::virtio_gpu::VirtioGpuStats;
use crate::virtio_gpu::VirtioPciGpu;
use crate::virtio_gpu::VirtioPciGpuOp;
use crate::virtio_gpu_3d::GpuShmMapPort;
use std::sync::Arc;

impl VirtPlatform {
    pub fn virtio_gpu_stats(&self) -> Option<VirtioGpuStats> {
        self.virtio_gpu.as_ref().map(VirtioPciGpu::stats)
    }

    /// The bound scanout's pixels, brought up to date first.
    pub fn virtio_gpu_scanout(&mut self) -> Option<VirtioGpuScanout<'_>> {
        self.virtio_gpu.as_mut().and_then(VirtioPciGpu::scanout)
    }

    /// Whether a virtio-gpu scanout is bound; cheap, copies no pixels.
    pub fn virtio_gpu_scanout_bound(&self) -> bool {
        self.virtio_gpu
            .as_ref()
            .is_some_and(VirtioPciGpu::scanout_bound)
    }

    /// Notify the VMM when the GPU forwards real Venus commands.
    pub fn install_venus_work_wake(&mut self, wake: Arc<crate::virtio_gpu_3d::VenusWorkWake>) {
        if let Some(device) = self.virtio_gpu.as_mut() {
            device.gpu.three_d.venus_work_wake = Some(wake);
        }
    }

    /// Wake signal for the host vblank waker thread; `Some` only when
    /// `BRIDGEVM_VBLANK_HZ` pacing is active on the virtio-gpu device.
    pub fn virtio_gpu_vblank_wake(&self) -> Option<Arc<VblankWakeState>> {
        self.virtio_gpu.as_ref().and_then(VirtioPciGpu::vblank_wake)
    }

    /// Request a guest scanout resize. Returns true when the geometry changed
    /// and the DISPLAY event + config-change interrupt were armed; the pending
    /// MSI-X is delivered by the next `drain_pending_msix_into` on the drain
    /// path. Returns false when no GPU is present or the size is a no-op.
    pub fn request_virtio_gpu_resolution(&mut self, width: u32, height: u32) -> bool {
        self.virtio_gpu
            .as_mut()
            .is_some_and(|gpu| gpu.request_display_resolution(width, height))
    }

    /// A writer of the virtio-gpu device's display file
    /// (`BRIDGEVM_DISPLAY_EXPORT_FB`) that shares the device's lock and
    /// sequence, so a host producer such as the ramfb exporter can publish
    /// into the same file. `None` without the device or without the file.
    pub fn display_framebuffer(&self) -> Option<DisplayFramebuffer> {
        let sink = self.virtio_gpu.as_ref()?.gpu.fb_sink.as_ref()?;
        Some(DisplayFramebuffer::sharing(sink))
    }

    /// Current virtio-gpu scanout geometry, if the device is present.
    pub fn virtio_gpu_resolution(&self) -> Option<(u32, u32)> {
        self.virtio_gpu
            .as_ref()
            .map(VirtioPciGpu::display_resolution)
    }

    pub fn set_virtio_gpu_shm_map_port(&mut self, port: Box<dyn GpuShmMapPort>) -> bool {
        let Some(window_size) = self.pcie.virtio_gpu_host_visible_bar_size() else {
            return false;
        };
        let Some(gpu) = self.virtio_gpu.as_mut() else {
            return false;
        };
        gpu.set_shm_map_port(port, window_size);
        true
    }

    /// virtio-gpu frame copies run without the platform lock (live VMM only;
    /// virtio_gpu/unlocked_copy.rs): the 2D device's on the kicking vCPU, the
    /// 3D device's blob flushes on its queue thread, so only after
    /// [`Self::set_virtio_gpu_queue_wake`]. Returns whether it is on.
    pub fn set_virtio_gpu_unlocked_copy(&mut self, enabled: bool) -> bool {
        self.virtio_gpu
            .as_mut()
            .is_some_and(|gpu| gpu.set_unlocked_copy(enabled))
    }

    /// The copy the last virtio-gpu kick queued. The vCPU takes it before it
    /// unlocks the platform, runs it ([`GpuCopy::run`]) in its own view of
    /// guest RAM, locks again and hands it to [`Self::finish_virtio_gpu_copy`].
    /// Until then neither virtio-gpu queue runs; a copy never finished leaves
    /// the display stopped.
    pub fn take_virtio_gpu_copy(&mut self) -> Option<GpuCopy> {
        self.virtio_gpu.as_mut()?.take_copy()
    }

    /// Complete `copy`'s command with its MSI-X and run the queues that
    /// waited for it; returns the next copy they queued, to run the same way.
    pub fn finish_virtio_gpu_copy(
        &mut self,
        copy: GpuCopy,
        mem: &mut dyn GuestMemoryMut,
    ) -> Option<GpuCopy> {
        self.virtio_gpu.as_mut()?.finish_copy(copy, mem);
        self.flush_virtio_gpu_pending_msix();
        self.take_virtio_gpu_copy()
    }

    /// The 3D device's control-queue kicks wake the thread `wake` unparks,
    /// which runs [`Self::service_virtio_gpu_queue_taking_msix`]. `false`,
    /// with nothing changed, without a 3D device.
    pub fn set_virtio_gpu_queue_wake(&mut self, wake: Arc<VirtioGpuQueueWake>) -> bool {
        let set = self
            .virtio_gpu
            .as_mut()
            .is_some_and(|gpu| gpu.set_queue_wake(wake));
        self.publish_virtio_gpu_control_notify();
        set
    }

    /// Tell the queue wake where the guest decodes the control queue's notify
    /// register now, after anything that can move or disable BAR4: a config
    /// write, a reset, a restore, the wake's install. The address counts only
    /// where this platform's dispatch routes it to that register.
    pub(crate) fn publish_virtio_gpu_control_notify(&self) {
        let Some(wake) = self.virtio_gpu.as_ref().and_then(VirtioPciGpu::queue_wake) else {
            return;
        };
        let register = crate::pcie::PcieMmioTarget {
            bdf: crate::pcie::VIRTIO_GPU_BDF,
            bar_index: 4,
            offset: crate::virtio_pci::PCI_NOTIFY_CFG_OFFSET,
        };
        let gpa = self
            .pcie
            .function_at(register.bdf)
            .and_then(|function| function.mmio_bar_range(register.bar_index))
            .map(|bar| bar.start + register.offset)
            .filter(|&gpa| {
                matches!(
                    crate::machine::device_at(gpa),
                    Some("pcie-mmio-32" | "pcie-mmio-64")
                ) && self.pcie.mmio_target(gpa) == Some(register)
            });
        wake.set_control_notify(gpa);
    }

    /// The queue thread's pass: the control queue and the fences retired
    /// since, taking only virtio-gpu's MSI-X into `out` for the caller to send
    /// once it unlocks. Other devices' messages stay for the vCPU drains.
    /// Returns the blob flush copy the pass queued: the thread runs it
    /// unlocked and hands it to [`Self::finish_virtio_gpu_copy_taking_msix`].
    pub fn service_virtio_gpu_queue_taking_msix(
        &mut self,
        mem: &mut dyn GuestMemoryMut,
        out: &mut Vec<MsixMessage>,
    ) -> Option<GpuCopy> {
        let control = self.pcie.virtio_gpu_msix_control();
        let dev = self.virtio_gpu.as_mut()?;
        dev.service_queue(mem);
        dev.drain_pending_msix_into(control.enabled, control.function_masked, out);
        dev.take_copy()
    }

    /// [`Self::finish_virtio_gpu_copy`] for the queue thread: the MSI-X go
    /// into `out`, as its pass's do.
    pub fn finish_virtio_gpu_copy_taking_msix(
        &mut self,
        copy: GpuCopy,
        mem: &mut dyn GuestMemoryMut,
        out: &mut Vec<MsixMessage>,
    ) -> Option<GpuCopy> {
        let control = self.pcie.virtio_gpu_msix_control();
        let dev = self.virtio_gpu.as_mut()?;
        dev.finish_copy(copy, mem);
        dev.drain_pending_msix_into(control.enabled, control.function_masked, out);
        dev.take_copy()
    }

    /// Avoid another platform lock hold on ordinary queue passes.
    pub fn has_virtio_gpu_queue_scanout(&self) -> bool {
        self.virtio_gpu.as_ref().is_some_and(|dev| {
            let gpu = &dev.gpu;
            gpu.scanout_async_present
                && !gpu.scanout_iosurface
                && (gpu.pending_3d_scanout.is_some() || gpu.async_present_pending.is_some())
        })
    }

    /// Called on the queue thread after sending the pass's interrupts.
    pub fn service_virtio_gpu_queue_scanout(&mut self) -> Option<std::time::Instant> {
        self.virtio_gpu.as_mut()?.gpu.queue_scanout_deadline()
    }

    pub fn virtio_gpu_host_visible_bar_base(&self) -> Option<u64> {
        self.pcie.virtio_gpu_host_visible_bar_base()
    }

    /// BAR2 holes ignore writes. Accept the whole pair store only while the
    /// 3D device is reset and neither of its beats can reach a live blob.
    pub fn can_ignore_reset_gpu_bar2_store(
        &self,
        syndrome: u64,
        word: u32,
        fault_va: u64,
        fault_ipa: u64,
        read_x: impl FnOnce(u32) -> Option<u64>,
    ) -> bool {
        let Some(dev) = self.virtio_gpu.as_ref() else {
            return false;
        };
        if dev.gpu.pci.status != 0 || !dev.gpu.three_d.has_backend() {
            return false;
        }
        let Some(first) = q_store_pair_fault_ipa(syndrome, word, fault_va, fault_ipa, read_x)
        else {
            return false;
        };
        let Some(last) = first.checked_add(Q_STORE_PAIR_BYTES - 1) else {
            return false;
        };
        // A guest can program BAR2 outside the machine's PCI memory window.
        if !PCIE_MMIO_64_PREFETCH.contains(first) || !PCIE_MMIO_64_PREFETCH.contains(last) {
            return false;
        }
        let (Some(base), Some(size)) = (
            self.pcie.virtio_gpu_host_visible_bar_base(),
            self.pcie.virtio_gpu_host_visible_bar_size(),
        ) else {
            return false;
        };
        // Windows resets the GPU before disabling PCI memory decoding.
        // Empty BAR2 ignores ordinary writes even while decoding is enabled.
        first >= base
            && last - base < size
            && !self.pcie.overlaps_bar_other_than_gpu_shm(first, last)
            && !dev
                .gpu
                .three_d
                .interval_overlaps(first - base, Q_STORE_PAIR_BYTES)
    }

    pub(crate) fn virtio_gpu_msix_access(&mut self, offset: u64, op: MmioOp) -> MmioOutcome {
        let Some(dev) = self.virtio_gpu.as_mut() else {
            return MmioOutcome::KnownUnimplemented("virtio-gpu-pci");
        };
        let is_write = matches!(op, MmioOp::Write { .. });
        let result = match op {
            MmioOp::Read { size } => dev.msix_bar_access(offset, VirtioPciGpuOp::Read { size }),
            MmioOp::Write { size, value } => {
                dev.msix_bar_access(offset, VirtioPciGpuOp::Write { size, value })
            }
        };
        if is_write {
            self.flush_virtio_gpu_pending_msix();
        }
        match result {
            VirtioGpuResult::ReadValue(v) => MmioOutcome::ReadValue(v),
            VirtioGpuResult::WriteAck => MmioOutcome::WriteAck,
        }
    }

    pub(crate) fn virtio_gpu_access(
        &mut self,
        offset: u64,
        op: MmioOp,
        mem: &mut dyn GuestMemoryMut,
    ) -> MmioOutcome {
        let Some(dev) = self.virtio_gpu.as_mut() else {
            return MmioOutcome::KnownUnimplemented("virtio-gpu-pci");
        };
        let result = match op {
            MmioOp::Read { size } => dev.access(offset, VirtioPciGpuOp::Read { size }, mem),
            MmioOp::Write { size, value } => {
                dev.access(offset, VirtioPciGpuOp::Write { size, value }, mem)
            }
        };
        dev.drain_completed_fences(mem);
        self.flush_virtio_gpu_pending_msix();
        match result {
            VirtioGpuResult::ReadValue(v) => MmioOutcome::ReadValue(v),
            VirtioGpuResult::WriteAck => MmioOutcome::WriteAck,
        }
    }

    pub(crate) fn second_display_access(
        &mut self,
        bar: usize,
        offset: u64,
        op: MmioOp,
        mem: &mut dyn GuestMemoryMut,
    ) -> MmioOutcome {
        let Some(dev) = self.second_display.as_mut() else {
            return MmioOutcome::KnownUnimplemented("second-display-pci");
        };
        let op = match op {
            MmioOp::Read { size } => VirtioPciGpuOp::Read { size },
            MmioOp::Write { size, value } => VirtioPciGpuOp::Write { size, value },
        };
        let result = match bar {
            1 => dev.msix_bar_access(offset, op),
            _ => dev.access(offset, op, mem),
        };
        self.flush_second_display_pending_msix();
        match result {
            VirtioGpuResult::ReadValue(v) => MmioOutcome::ReadValue(v),
            VirtioGpuResult::WriteAck => MmioOutcome::WriteAck,
        }
    }

    /// [`Self::request_virtio_gpu_resolution`] for the second display.
    pub fn request_second_display_resolution(&mut self, width: u32, height: u32) -> bool {
        self.second_display
            .as_mut()
            .is_some_and(|gpu| gpu.request_display_resolution(width, height))
    }

    /// Retire host-paced vblank NOPs and venus fences, then flush their
    /// interrupts without guest MMIO. Completion must not depend on the guest
    /// touching the device: a guest blocked in vkWaitForFences sits in WFI
    /// generating no virtio-gpu accesses, so the per-exit drain path calls this
    /// while timer exits keep it running.
    pub fn poll_virtio_gpu_fences(&mut self, mem: &mut dyn GuestMemoryMut) {
        if let Some(dev) = self.virtio_gpu.as_mut() {
            dev.service_deferred_3d_scanout();
            dev.drain_host_vblank(mem);
            dev.drain_completed_fences(mem);
            self.flush_virtio_gpu_pending_msix();
        }
        if let Some(dev) = self.second_display.as_mut() {
            dev.drain_host_vblank(mem);
            self.flush_second_display_pending_msix();
        }
    }
}
