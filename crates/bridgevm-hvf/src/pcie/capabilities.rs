//! Capability-list traversal and MSI / MSI-X capability register semantics.

use super::*;

/// Function-level MSI-X control bits from the PCI capability.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct MsixFunctionControl {
    pub enabled: bool,
    pub function_masked: bool,
}

/// Guest-programmed standard MSI state for the Intel HDA endpoint.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct HdaMsiConfig {
    pub enabled: bool,
    pub address: u64,
    pub data: u32,
}

// ---- MSI-X capability builder -----------------------------------------------

/// The standard MSI capability id (PCI capability list entry type `0x05`).
pub const CAP_ID_MSI: u8 = 0x05;

/// The MSI-X capability id (PCI capability list entry type `0x11`).
pub const CAP_ID_MSIX: u8 = 0x11;

/// The PCI Power Management capability id and its PMC D1/D2 support bits.
pub const CAP_ID_PM: u8 = 0x01;
const PM_CAP_D1: u16 = 1 << 9;
const PM_CAP_D2: u16 = 1 << 10;

impl Function {
    /// Read a dword out of the sparse capability bytes (zero-filled).
    pub(crate) fn read_capability_dword(&self, reg: u16) -> u32 {
        u32::from_le_bytes([0, 1, 2, 3].map(|byte| self.capability_byte(reg + byte)))
    }

    fn capability_word(&self, off: u16) -> u16 {
        u16::from_le_bytes([self.capability_byte(off), self.capability_byte(off + 1)])
    }

    pub(crate) fn capability_byte(&self, off: u16) -> u8 {
        self.cap_bytes
            .iter()
            .find_map(|&(o, v)| (o == off).then_some(v))
            .unwrap_or(0)
    }

    pub(crate) fn set_capability_byte(&mut self, off: u16, value: u8) {
        if let Some((_, v)) = self.cap_bytes.iter_mut().find(|(o, _)| *o == off) {
            *v = value;
        } else {
            self.cap_bytes.push((off, value));
        }
    }

    /// Handle writes into a standard MSI or MSI-X capability. Standard MSI
    /// exposes only Enable, the 64-bit message address, and Message Data as
    /// writable. MSI-X exposes only function mask and enable here; its message
    /// fields live in the device's MSI-X table BAR.
    pub(crate) fn write_capability_dword(&mut self, reg: u16, value: u32) -> bool {
        if self.write_msi_capability_dword(reg, value) || self.write_pm_capability_dword(reg, value)
        {
            return true;
        }
        let Some(cap) = self.msix_capability_offset() else {
            return false;
        };
        let cap_end = cap + MsixCapability::SIZE_BYTES;
        if reg + 4 <= cap || reg >= cap_end {
            return false;
        }

        // Only Enable and Function Mask, the top bits of Message Control.
        let control_high = cap + 3;
        if let Some(byte) = control_high.checked_sub(reg).filter(|byte| *byte < 4) {
            let incoming = value.to_le_bytes()[usize::from(byte)];
            let current = self.capability_byte(control_high);
            self.set_capability_byte(control_high, (current & !0xc0) | (incoming & 0xc0));
        }
        true
    }

    /// PMCSR PowerState (bits 1:0) is writable, with the PCI PM rules QEMU's
    /// `pci_pm_update` applies: unsupported D1/D2 and transitions to a lower
    /// non-D0 state keep the old state. Windows writes D3hot at shutdown and
    /// polls until it reads back; a read-only D0 made it poll for seconds.
    pub(crate) fn write_pm_capability_dword(&mut self, reg: u16, value: u32) -> bool {
        let Some(cap) = self.capability_offset(CAP_ID_PM) else {
            return false;
        };
        let pmcsr = cap + 4;
        if reg != pmcsr {
            return false;
        }
        let pmc = self.capability_word(cap + 2);
        let current = self.capability_byte(pmcsr);
        let old = current & 0x03;
        let requested = (value & 0x03) as u8;
        let unsupported = (requested == 1 && pmc & PM_CAP_D1 == 0)
            || (requested == 2 && pmc & PM_CAP_D2 == 0)
            || (old != 0 && requested != 0 && requested < old);
        if !unsupported {
            self.set_capability_byte(pmcsr, (current & !0x03) | requested);
        }
        true
    }

    pub(crate) fn write_msi_capability_dword(&mut self, reg: u16, value: u32) -> bool {
        let Some(cap) = self.capability_offset(CAP_ID_MSI) else {
            return false;
        };
        let cap_end = cap + HDA_MSI_CAP_BYTES.len() as u16;
        if reg + 4 <= cap || reg >= cap_end {
            return false;
        }

        for (byte, incoming) in value.to_le_bytes().into_iter().enumerate() {
            let off = reg + byte as u16;
            match off.checked_sub(cap) {
                Some(2) => {
                    let current = self.capability_byte(off);
                    self.set_capability_byte(off, (current & !0x01) | (incoming & 0x01));
                }
                Some(4) => self.set_capability_byte(off, incoming & !0x03),
                Some(5..=13) => self.set_capability_byte(off, incoming),
                _ => {}
            }
        }
        true
    }

    pub(crate) fn msi_config(&self) -> Option<HdaMsiConfig> {
        let cap = self.capability_offset(CAP_ID_MSI)?;
        let low = self.read_capability_dword(cap + 4);
        let high = self.read_capability_dword(cap + 8);
        Some(HdaMsiConfig {
            enabled: self.capability_word(cap + 2) & 0x0001 != 0,
            address: (u64::from(high) << 32) | u64::from(low),
            data: u32::from(self.capability_word(cap + 12)),
        })
    }

    pub(crate) fn msix_control(&self) -> Option<MsixFunctionControl> {
        let control = self.capability_word(self.msix_capability_offset()? + 2);
        Some(MsixFunctionControl {
            enabled: control & 0x8000 != 0,
            function_masked: control & 0x4000 != 0,
        })
    }

    pub(crate) fn msix_capability_offset(&self) -> Option<u16> {
        self.capability_offset(CAP_ID_MSIX)
    }

    pub(crate) fn capability_offset(&self, capability_id: u8) -> Option<u16> {
        let mut cap = self.cap_ptr;
        for _ in 0..32 {
            if cap == 0 {
                return None;
            }
            let off = u16::from(cap);
            if self.capability_byte(off) == capability_id {
                return Some(off);
            }
            cap = self.capability_byte(off + 1);
        }
        None
    }
}
