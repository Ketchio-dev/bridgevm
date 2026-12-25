//! Aggregation and draining of device MSI-X messages and legacy SPI level changes.

use super::*;
use crate::msix::MsixMessage;
use crate::pcie::{
    NVME_BDF, SECOND_DISPLAY_BDF, VIRTIO_BLK_BDF, VIRTIO_CONSOLE_BDF, VIRTIO_FS_BDF,
    VIRTIO_GPU_BDF, VIRTIO_NET_BDF, XHCI_BDF,
};

impl VirtPlatform {
    /// Drain MSI-X messages raised by PCIe devices since the last call. The live
    /// HVF run loop turns these into `hv_gic_send_msi` calls after configuring
    /// Apple `hv_gic`'s MSI frame.
    pub fn take_pending_msix(&mut self) -> Vec<MsixMessage> {
        std::mem::take(&mut self.pending_msix)
    }

    /// Drain pending MSI-X messages into caller-owned storage.
    pub fn drain_pending_msix_into(&mut self, out: &mut Vec<MsixMessage>) {
        out.append(&mut self.pending_msix);
    }

    /// Drain level changes for legacy SPI-backed devices such as virtio-mmio.
    /// The live HVF loop turns these into `hv_gic_set_spi(intid, level)`.
    pub fn take_pending_spi_levels(&mut self) -> Vec<(u32, bool)> {
        std::mem::take(&mut self.pending_spi_levels)
    }

    /// Drain pending SPI level changes into caller-owned storage.
    pub fn drain_pending_spi_levels_into(&mut self, out: &mut Vec<(u32, bool)>) {
        out.append(&mut self.pending_spi_levels);
    }

    pub(crate) fn queue_nvme_completion_msix(&mut self) {
        let control = self.pcie.msix_control(NVME_BDF);
        // Every entry is in guest RAM by now: one message per vector tells of
        // them all.
        let completions = &mut self.nvme_completion_scratch;
        completions.sort_unstable_by_key(|completion| completion.vector);
        completions.dedup_by_key(|completion| completion.vector);
        for completion in &self.nvme_completion_scratch {
            if let Some(message) =
                self.nvme
                    .raise_msix(completion.vector, control.enabled, control.function_masked)
            {
                self.pending_msix.push(message);
            }
        }
        self.nvme_completion_scratch.clear();
    }

    pub(crate) fn flush_nvme_pending_msix(&mut self) {
        let control = self.pcie.msix_control(NVME_BDF);
        self.nvme.drain_pending_msix_into(
            control.enabled,
            control.function_masked,
            &mut self.pending_msix,
        );
    }

    pub(crate) fn queue_xhci_completion_msix(&mut self) {
        if !self.devices.xhci_present {
            return;
        }
        let control = self.pcie.msix_control(XHCI_BDF);
        self.xhci.raise_pending_interrupter_msix_into(
            control.enabled,
            control.function_masked,
            &mut self.pending_msix,
        );
    }

    pub(crate) fn flush_xhci_pending_msix(&mut self) {
        if !self.devices.xhci_present {
            return;
        }
        let control = self.pcie.msix_control(XHCI_BDF);
        self.xhci.drain_pending_msix_into(
            control.enabled,
            control.function_masked,
            &mut self.pending_msix,
        );
    }

    pub(crate) fn flush_pci_boot_media_pending_msix(&mut self) {
        if let Some(dev) = self.pci_boot_media.as_mut() {
            let control = self.pcie.msix_control(VIRTIO_BLK_BDF);
            dev.drain_pending_msix_into(
                control.enabled,
                control.function_masked,
                &mut self.pending_msix,
            );
        }
    }

    pub(crate) fn flush_virtio_net_pending_msix(&mut self) {
        if let Some(dev) = self.virtio_net.as_mut() {
            let control = self.pcie.msix_control(VIRTIO_NET_BDF);
            dev.drain_pending_msix_into(
                control.enabled,
                control.function_masked,
                &mut self.pending_msix,
            );
        }
    }

    pub(crate) fn flush_hda_pending_msi(&mut self) {
        if let Some(hda) = self.hda.as_mut() {
            let config = self.pcie.hda_msi_config();
            hda.drain_pending_msi_into(
                config.enabled,
                config.address,
                config.data,
                &mut self.pending_msix,
            );
        }
    }

    pub(crate) fn flush_virtio_gpu_pending_msix(&mut self) {
        if let Some(dev) = self.virtio_gpu.as_mut() {
            let control = self.pcie.msix_control(VIRTIO_GPU_BDF);
            dev.drain_pending_msix_into(
                control.enabled,
                control.function_masked,
                &mut self.pending_msix,
            );
        }
    }

    pub(crate) fn flush_second_display_pending_msix(&mut self) {
        if let Some(dev) = self.second_display.as_mut() {
            let control = self.pcie.msix_control(SECOND_DISPLAY_BDF);
            dev.drain_pending_msix_into(
                control.enabled,
                control.function_masked,
                &mut self.pending_msix,
            );
        }
    }

    pub(crate) fn flush_virtio_fs_pending_msix(&mut self) {
        if let Some(dev) = self.virtio_fs.as_mut() {
            let control = self.pcie.msix_control(VIRTIO_FS_BDF);
            dev.drain_pending_msix_into(
                control.enabled,
                control.function_masked,
                &mut self.pending_msix,
            );
        }
    }

    pub(crate) fn flush_virtio_console_pending_msix(&mut self) {
        if let Some(dev) = self.virtio_console.as_mut() {
            let control = self.pcie.msix_control(VIRTIO_CONSOLE_BDF);
            dev.drain_pending_msix_into(
                control.enabled,
                control.function_masked,
                &mut self.pending_msix,
            );
        }
    }
}
