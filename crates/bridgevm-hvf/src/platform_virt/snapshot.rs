//! VirtPlatform checkpoint serialize and restore.

use super::*;
use crate::msix::MsixMessage;
use crate::ramfb::RAMFB_FW_CFG_FILE;

impl VirtPlatform {
    /// Have the TPM keep its volatile state (PCRs, sessions) for the process
    /// that continues this VM. Nothing to do without a TPM.
    pub fn save_tpm_volatile(&mut self) -> std::io::Result<()> {
        match self.tpm_tis.as_mut() {
            Some(tpm) => tpm
                .save_volatile()
                .map_err(|error| std::io::Error::other(format!("the TPM's state: {error}"))),
            None => Ok(()),
        }
    }

    /// The resume is final: no later guest reset may load the TPM's saved state.
    pub fn drop_saved_tpm_volatile(&mut self) -> std::io::Result<()> {
        match self.tpm_tis.as_mut() {
            Some(tpm) => tpm
                .drop_saved_volatile()
                .map_err(|error| std::io::Error::other(format!("the TPM's state: {error}"))),
            None => Ok(()),
        }
    }

    pub fn snapshot_state(&mut self) -> Vec<u8> {
        let mut out = crate::checkpoint::StateWriter::new();
        out.write_u32(2);
        out.write_blob(&self.pcie.snapshot_state());
        out.write_blob(&self.nvme.snapshot_state());
        out.write_blob(&self.flash_vars.snapshot_state());
        out.write_blob(&self.fw_cfg.snapshot_state());
        out.write_blob(&self.uart.snapshot_state());
        out.write_blob(&self.rtc.snapshot_state());
        out.write_blob(&self.xhci.snapshot_state());
        out.write_blob(&self.ramfb.snapshot_state());
        out.write_blob(&self.acpi_ged.snapshot_state());
        // One presence flag and blob per optional device. The first was once an
        // installer disc on virtio-mmio.
        out.write_bool(false);
        for device in [
            self.pci_boot_media
                .as_ref()
                .map(|device| device.snapshot_state()),
            self.virtio_net
                .as_ref()
                .map(|device| device.snapshot_state()),
            self.virtio_gpu
                .as_mut()
                .map(|device| device.snapshot_state()),
            self.virtio_console
                .as_ref()
                .map(|device| device.snapshot_state()),
            self.hda.as_ref().map(|device| device.snapshot_state()),
            self.tpm_tis.as_ref().map(|device| device.snapshot_state()),
            self.tpm_ppi.as_ref().map(|device| device.snapshot_state()),
            self.second_display
                .as_mut()
                .map(|device| device.snapshot_state()),
        ] {
            out.write_bool(device.is_some());
            if let Some(state) = device {
                out.write_blob(&state);
            }
        }

        out.write_u32(self.pending_msix.len() as u32);
        for message in &self.pending_msix {
            out.write_u16(message.vector);
            out.write_u16(0);
            out.write_u32(message.data);
            out.write_u64(message.address);
        }

        out.write_u32(self.pending_spi_levels.len() as u32);
        for &(intid, level) in &self.pending_spi_levels {
            out.write_u32(intid);
            out.write_bool(level);
            out.write_u8(0);
            out.write_u16(0);
        }

        // Once four flags of a report on the NVMe bring-up.
        for _ in 0..4 {
            out.write_bool(false);
        }
        if let Some(gpio) = self.wake_gpio.as_ref() {
            out.write_blob(&gpio.snapshot_state());
        }
        if let Some(folder) = self.virtio_fs.as_ref() {
            out.write_blob(&folder.snapshot_state());
        }
        out.into_inner()
    }

    pub fn restore_state(&mut self, data: &[u8]) {
        let mut input = crate::checkpoint::StateReader::new(data);
        assert_eq!(
            input.read_u32(),
            2,
            "unsupported VirtPlatform snapshot version"
        );

        self.pcie.restore_state(&input.read_blob());
        self.publish_virtio_gpu_control_notify();
        self.nvme.restore_state(&input.read_blob());
        self.flash_vars.restore_state(&input.read_blob());
        self.fw_cfg.restore_state(&input.read_blob());
        self.uart.restore_state(&input.read_blob());
        self.rtc.restore_state(&input.read_blob());
        self.xhci.restore_state(&input.read_blob());
        self.ramfb.restore_state(&input.read_blob());
        // The guest wrote this file; the next fw_cfg write reads it again.
        if let Some(config) = self.ramfb.config() {
            self.fw_cfg
                .add_writable_file(RAMFB_FW_CFG_FILE, config.to_be_bytes().to_vec());
        }
        self.acpi_ged.restore_state(&input.read_blob());
        assert!(!input.read_bool(), "a disc on virtio-mmio on restore");
        macro_rules! restore_optional {
            ($($device:ident),*) => {$(
                assert_eq!(
                    input.read_bool(),
                    self.$device.is_some(),
                    concat!(stringify!($device), " presence mismatch on restore")
                );
                if let Some(device) = self.$device.as_mut() {
                    device.restore_state(&input.read_blob());
                }
            )*};
        }
        restore_optional!(
            pci_boot_media,
            virtio_net,
            virtio_gpu,
            virtio_console,
            hda,
            tpm_tis,
            tpm_ppi,
            second_display
        );

        self.pending_msix.clear();
        let pending_msix = input.read_u32() as usize;
        self.pending_msix.reserve(pending_msix);
        for _ in 0..pending_msix {
            let vector = input.read_u16();
            assert_eq!(input.read_u16(), 0, "invalid pending MSI-X snapshot");
            let data = input.read_u32();
            let address = input.read_u64();
            self.pending_msix.push(MsixMessage {
                vector,
                address,
                data,
            });
        }

        self.pending_spi_levels.clear();
        let pending_spis = input.read_u32() as usize;
        self.pending_spi_levels.reserve(pending_spis);
        for _ in 0..pending_spis {
            let intid = input.read_u32();
            let level = input.read_bool();
            assert_eq!(input.read_u8(), 0, "invalid pending SPI snapshot");
            assert_eq!(input.read_u16(), 0, "invalid pending SPI snapshot");
            self.pending_spi_levels.push((intid, level));
        }

        for _ in 0..4 {
            input.read_bool();
        }
        // A VM saved before it had the wake button gets it at its next boot.
        if let Some(gpio) = self.wake_gpio.as_mut() {
            if !input.cursor.is_finished() {
                gpio.restore_state(&input.read_blob());
            }
        }
        // The saved VM had it too: suspend.rs compares the VMs' shapes.
        if let Some(folder) = self.virtio_fs.as_mut() {
            folder.restore_state(&input.read_blob());
        }
        if self.guest_asleep() {
            println!("BVSLEEP asleep");
        }

        self.nvme_completion_scratch.clear();
        self.host_now = None;
        self.xhci_dci3_last_emission = None;
        self.xhci_dci5_last_emission = None;
        input.finish();
    }
}
