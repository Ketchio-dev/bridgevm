//! The virtio vendor capabilities that point a modern driver at BAR4.

const VIRTIO_PCI_CAP_VENDOR: u8 = 0x09;
const VIRTIO_PCI_CAP_COMMON_CFG: u8 = 1;
const VIRTIO_PCI_CAP_NOTIFY_CFG: u8 = 2;
const VIRTIO_PCI_CAP_ISR_CFG: u8 = 3;
const VIRTIO_PCI_CAP_DEVICE_CFG: u8 = 4;
const VIRTIO_PCI_CAP_SHARED_MEMORY_CFG: u8 = 8;

const VIRTIO_PCI_BAR4: u8 = 4;
const COMMON_CAP: u8 = 0x40;
const NOTIFY_CAP: u8 = 0x50;
const ISR_CAP: u8 = 0x64;
const DEVICE_CAP: u8 = 0x74;
const SHARED_MEMORY_CAP: u8 = 0x90;

const VIRTIO_PCI_COMMON_CFG_OFFSET: u32 = 0x0000;
const VIRTIO_PCI_ISR_CFG_OFFSET: u32 = 0x1000;
const VIRTIO_PCI_DEVICE_CFG_OFFSET: u32 = 0x2000;
const VIRTIO_PCI_NOTIFY_CFG_OFFSET: u32 = 0x3000;
const VIRTIO_PCI_CFG_REGION_SIZE: u32 = 0x1000;
const VIRTIO_PCI_NOTIFY_OFF_MULTIPLIER: u32 = 4;

pub(super) struct VirtioCapabilityList {
    pub cap_ptr: u8,
    pub cap_bytes: Vec<(u16, u8)>,
}

impl VirtioCapabilityList {
    /// Append one capability; `extra` follows the 16 common bytes.
    fn push(
        &mut self,
        (at, next): (u8, u8),
        cfg_type: u8,
        (bar, id): (u8, u8),
        offset: u32,
        length: u32,
        extra: &[u8],
    ) {
        let mut bytes = vec![
            VIRTIO_PCI_CAP_VENDOR,
            next,
            16 + extra.len() as u8,
            cfg_type,
            bar,
            id,
            0,
            0,
        ];
        bytes.extend(offset.to_le_bytes());
        bytes.extend(length.to_le_bytes());
        bytes.extend(extra);
        self.cap_bytes.extend((u16::from(at)..).zip(bytes));
    }
}

/// The transport capabilities, chained to the MSI-X capability at
/// `msix_cap_offset`. `shared_memory` is a region's id, BAR and length.
pub(super) fn capability_list(
    msix_cap_offset: u8,
    shared_memory: Option<(u8, u8, u64)>,
) -> VirtioCapabilityList {
    let mut caps = VirtioCapabilityList {
        cap_ptr: COMMON_CAP,
        cap_bytes: Vec::new(),
    };
    let after_device = if shared_memory.is_some() {
        SHARED_MEMORY_CAP
    } else {
        msix_cap_offset
    };
    let multiplier = VIRTIO_PCI_NOTIFY_OFF_MULTIPLIER.to_le_bytes();
    for (place, cfg_type, offset, extra) in [
        (
            (COMMON_CAP, NOTIFY_CAP),
            VIRTIO_PCI_CAP_COMMON_CFG,
            VIRTIO_PCI_COMMON_CFG_OFFSET,
            &[][..],
        ),
        (
            (NOTIFY_CAP, ISR_CAP),
            VIRTIO_PCI_CAP_NOTIFY_CFG,
            VIRTIO_PCI_NOTIFY_CFG_OFFSET,
            &multiplier[..],
        ),
        (
            (ISR_CAP, DEVICE_CAP),
            VIRTIO_PCI_CAP_ISR_CFG,
            VIRTIO_PCI_ISR_CFG_OFFSET,
            &[],
        ),
        (
            (DEVICE_CAP, after_device),
            VIRTIO_PCI_CAP_DEVICE_CFG,
            VIRTIO_PCI_DEVICE_CFG_OFFSET,
            &[],
        ),
    ] {
        caps.push(
            place,
            cfg_type,
            (VIRTIO_PCI_BAR4, 0),
            offset,
            VIRTIO_PCI_CFG_REGION_SIZE,
            extra,
        );
    }
    if let Some((shmid, bar, length)) = shared_memory {
        // The 64-bit form: the high offset and length halves follow.
        let mut high = [0; 8];
        high[4..].copy_from_slice(&((length >> 32) as u32).to_le_bytes());
        caps.push(
            (SHARED_MEMORY_CAP, msix_cap_offset),
            VIRTIO_PCI_CAP_SHARED_MEMORY_CFG,
            (bar, shmid),
            0,
            length as u32,
            &high,
        );
    }
    caps
}
