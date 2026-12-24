//! virtio-blk wire constants: ids, register offsets, feature bits, request types and status codes.

use crate::machine;
pub const INSTALLER_ISO_SLOT: u64 = machine::VIRTIO_MMIO_COUNT - 1;
pub(crate) const VERSION_LEGACY: u32 = 1;
pub(crate) const DEVICE_ID_BLOCK: u32 = 2;
pub(crate) const REG_GUEST_PAGE_SIZE: u64 = 0x028;
pub(crate) const REG_QUEUE_ALIGN: u64 = 0x03c;
pub(crate) const REG_QUEUE_PFN: u64 = 0x040;
pub(crate) const REG_CONFIG: u64 = 0x100;
pub(crate) const VIRTIO_BLK_F_SEG_MAX: u32 = 1 << 2;
pub(crate) const VIRTIO_BLK_F_RO: u32 = 1 << 5;
pub(crate) const VIRTIO_BLK_F_BLK_SIZE: u32 = 1 << 6;
pub(crate) const QUEUE_MAX: u16 = 128;
pub(crate) const SECTOR_SIZE: u64 = 512;
pub(crate) const READ_CHUNK_BYTES: usize = 64 * 1024;
pub(crate) const VIRTIO_BLK_T_IN: u32 = 0;
pub(crate) const VIRTIO_BLK_S_OK: u8 = 0;
pub(crate) const VIRTIO_BLK_S_IOERR: u8 = 1;
pub(crate) const VIRTIO_BLK_S_UNSUPP: u8 = 2;
