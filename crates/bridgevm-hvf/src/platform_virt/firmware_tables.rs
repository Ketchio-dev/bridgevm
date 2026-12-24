//! Firmware handoff: fw_cfg blob registration, DTB, fw_cfg MMIO, ramfb config, pflash var store.

use super::*;
use crate::fwcfg::GuestMemoryMut;
use crate::ramfb::RamfbConfig;
use crate::ramfb::RAMFB_FW_CFG_FILE;

impl VirtPlatform {
    /// Load the writable pflash bank backing bytes. Live HVF code leaves the vars
    /// bank unmapped so NOR command/status reads and writes trap here instead of
    /// being treated as plain RAM stores.
    pub fn load_flash_vars(&mut self, data: &[u8]) {
        self.flash_vars.load(data);
    }

    /// The variable bank (erased bytes past the vars file), to fill before the guest runs.
    pub fn flash_vars_mut(&mut self) -> &mut [u8] {
        self.flash_vars.bank_mut()
    }

    /// Snapshot the writable pflash variable bank, including guest writes
    /// accepted through the NOR command protocol.
    pub fn flash_vars_image(&self) -> &[u8] {
        self.flash_vars.image()
    }

    /// The variable bank's change count (`P30NorFlash::changes`).
    pub fn flash_vars_changes(&self) -> u64 {
        self.flash_vars.changes()
    }

    pub fn ramfb_config(&self) -> Option<RamfbConfig> {
        if !self.devices.ramfb_present {
            return None;
        }
        self.ramfb.config()
    }

    /// The generated device tree blob (DTB magic `0xd00dfeed`).
    pub fn dtb(&self) -> &[u8] {
        &self.dtb
    }

    pub(crate) fn fw_cfg_access(
        &mut self,
        offset: u64,
        op: MmioOp,
        mem: &mut dyn GuestMemoryMut,
    ) -> MmioOutcome {
        match op {
            MmioOp::Read { size } => MmioOutcome::ReadValue(self.fw_cfg.mmio_read(offset, size)),
            MmioOp::Write { size, value } => {
                self.fw_cfg.mmio_write(offset, size, value, mem);
                self.refresh_ramfb();
                MmioOutcome::WriteAck
            }
        }
    }

    pub(crate) fn refresh_ramfb(&mut self) {
        if !self.devices.ramfb_present {
            return;
        }
        if let Some(bytes) = self.fw_cfg.file_bytes(RAMFB_FW_CFG_FILE) {
            self.ramfb.update_from_fw_cfg(bytes);
        }
    }
}
