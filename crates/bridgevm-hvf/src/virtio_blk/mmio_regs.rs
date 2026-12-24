//! virtio-MMIO register read/write behaviour, device-config space, queue reset.

use super::VIRTIO_BLK_F_RO;
use super::*;
use crate::fwcfg::GuestMemoryMut;
use crate::platform_virt::MmioOutcome;

impl VirtioMmioBlock {
    pub fn access(
        &mut self,
        offset: u64,
        is_write: bool,
        size: u8,
        value: u64,
        mem: &mut dyn GuestMemoryMut,
    ) -> MmioOutcome {
        if !is_write {
            return MmioOutcome::ReadValue(self.read(offset, size));
        }
        self.write(offset, size, value, mem);
        MmioOutcome::WriteAck
    }

    pub(crate) fn read(&self, offset: u64, size: u8) -> u64 {
        let value = match offset {
            REG_MAGIC => u64::from(MAGIC_VALUE),
            REG_VERSION => u64::from(VERSION_LEGACY),
            REG_DEVICE_ID => u64::from(DEVICE_ID_BLOCK),
            REG_VENDOR_ID => u64::from(VENDOR_ID_COMPAT),
            REG_DEVICE_FEATURES => u64::from(VIRTIO_BLK_F_RO | VIRTIO_BLK_F_BLK_SIZE),
            REG_DRIVER_FEATURES => {
                u64::from(self.driver_features[self.driver_features_sel.min(1) as usize])
            }
            REG_QUEUE_NUM_MAX => {
                if self.queue_sel == 0 {
                    u64::from(QUEUE_MAX)
                } else {
                    0
                }
            }
            REG_QUEUE_NUM => u64::from(self.queue_num),
            REG_QUEUE_READY => u64::from(self.queue_ready as u32),
            REG_QUEUE_PFN => {
                if self.queue_ready && self.guest_page_size != 0 {
                    self.queue_desc / u64::from(self.guest_page_size)
                } else {
                    0
                }
            }
            REG_INTERRUPT_STATUS => u64::from(self.interrupt_status),
            REG_STATUS => u64::from(self.status),
            REG_QUEUE_DESC_LOW => self.queue_desc & 0xffff_ffff,
            REG_QUEUE_DESC_HIGH => self.queue_desc >> 32,
            REG_QUEUE_DRIVER_LOW => self.queue_driver & 0xffff_ffff,
            REG_QUEUE_DRIVER_HIGH => self.queue_driver >> 32,
            REG_QUEUE_DEVICE_LOW => self.queue_device & 0xffff_ffff,
            REG_QUEUE_DEVICE_HIGH => self.queue_device >> 32,
            REG_CONFIG_GENERATION => 0,
            o if o >= REG_CONFIG => self.config_read(o - REG_CONFIG, size),
            _ => 0,
        };
        mask_to_size(value, size)
    }

    pub(crate) fn write(
        &mut self,
        offset: u64,
        _size: u8,
        value: u64,
        mem: &mut dyn GuestMemoryMut,
    ) {
        match offset {
            REG_DEVICE_FEATURES_SEL => self.device_features_sel = value as u32,
            REG_DRIVER_FEATURES_SEL => self.driver_features_sel = value as u32,
            REG_DRIVER_FEATURES => {
                if self.driver_features_sel < 2 {
                    self.driver_features[self.driver_features_sel as usize] = value as u32;
                }
            }
            REG_GUEST_PAGE_SIZE => {
                if value != 0 {
                    self.guest_page_size = value as u32;
                }
            }
            REG_QUEUE_SEL => self.queue_sel = value as u32,
            REG_QUEUE_NUM => {
                if self.queue_sel == 0 {
                    self.queue_num = value.min(u64::from(QUEUE_MAX)) as u16;
                }
            }
            REG_QUEUE_ALIGN => {
                if value != 0 {
                    self.queue_align = value as u32;
                    if self.queue_ready {
                        self.derive_legacy_queue_addresses();
                    }
                }
            }
            REG_QUEUE_PFN => {
                if self.queue_sel == 0 && value != 0 {
                    self.queue_desc = value.saturating_mul(u64::from(self.guest_page_size));
                    self.queue_ready = true;
                    self.derive_legacy_queue_addresses();
                } else if self.queue_sel == 0 {
                    self.queue_ready = false;
                    self.last_avail_idx = 0;
                }
            }
            REG_QUEUE_NOTIFY => self.notify_mmio_queue(value, mem),
            REG_INTERRUPT_ACK => self.interrupt_status &= !(value as u32),
            REG_STATUS => {
                self.status = value as u32;
                if value == 0 {
                    self.reset_queue();
                }
            }
            _ => {}
        }
    }

    pub(crate) fn reset_queue(&mut self) {
        self.device_features_sel = 0;
        self.driver_features_sel = 0;
        self.driver_features = [0; 2];
        self.guest_page_size = 4096;
        self.queue_sel = 0;
        self.queue_num = 0;
        self.queue_ready = false;
        self.queue_desc = 0;
        self.queue_driver = 0;
        self.queue_device = 0;
        self.queue_align = 4096;
        self.interrupt_status = 0;
        self.last_avail_idx = 0;
    }

    pub(crate) fn config_read(&self, offset: u64, size: u8) -> u64 {
        let capacity = self.backend.capacity_sectors();
        let mut config = [0u8; 0x40];
        config[0..8].copy_from_slice(&capacity.to_le_bytes());
        // A request is a header, its data segments and a status byte.
        config[0x0c..0x10].copy_from_slice(&(u32::from(QUEUE_MAX) - 2).to_le_bytes());
        config[0x14..0x18].copy_from_slice(&(SECTOR_SIZE as u32).to_le_bytes());
        read_le_from_bytes(&config, offset, size).unwrap_or(0)
    }
}
