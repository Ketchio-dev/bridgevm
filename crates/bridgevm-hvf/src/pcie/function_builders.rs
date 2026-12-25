//! Constructors that assemble each modelled endpoint config space.

use super::*;

/// The read-only identity registers of an endpoint.
struct Identity {
    bdf: (u8, u8, u8),
    vendor: u16,
    device: u16,
    class: u32,
    revision: u8,
    subsystem_vendor: u16,
    subsystem: u16,
}

/// Place a capability at `offset` in config space.
fn at(offset: u8, bytes: &[u8]) -> impl Iterator<Item = (u16, u8)> + '_ {
    (u16::from(offset)..).zip(bytes.iter().copied())
}

impl Function {
    /// No endpoint advertises an interrupt pin: this platform routes no legacy
    /// INTx for PCI slots, and Windows would reserve an unroutable IRQ line for
    /// one and fail with a resource conflict.
    fn endpoint(id: Identity, cap_ptr: u8, cap_bytes: Vec<(u16, u8)>) -> Self {
        Self {
            bdf: id.bdf,
            vendor_device: (u32::from(id.device) << 16) | u32::from(id.vendor),
            revision_class: (id.class << 8) | u32::from(id.revision),
            subsystem_ids: (u32::from(id.subsystem) << 16) | u32::from(id.subsystem_vendor),
            command: 0,
            bars: [Bar::default(); NUM_BARS],
            cap_ptr,
            interrupt_pin: 0,
            cap_bytes,
        }
    }

    /// A modern virtio endpoint: MSI-X in BAR1, the register windows in BAR4.
    fn virtio(
        id: Identity,
        bar1_size: u32,
        bar4_size: u32,
        msix_cap_offset: u8,
        msix: MsixCapability,
        shared_memory: Option<(u8, u8, u64)>,
    ) -> Self {
        let mut caps = virtio_caps::capability_list(msix_cap_offset, shared_memory);
        caps.cap_bytes
            .extend(at(msix_cap_offset, &msix.to_bytes(0)));
        let mut function = Self::endpoint(id, caps.cap_ptr, caps.cap_bytes);
        function.bars[1] = Bar::memory32(bar1_size);
        function.bars[4] = Bar::memory32(bar4_size);
        function
    }

    /// BridgeVM's PCIe host bridge at `00:00.0`: type-0 header, no BARs, no
    /// capabilities.
    pub(crate) fn host_bridge() -> Self {
        Self::endpoint(
            Identity {
                bdf: (0, 0, 0),
                vendor: HOST_BRIDGE_VENDOR_ID,
                device: HOST_BRIDGE_DEVICE_ID,
                class: HOST_BRIDGE_CLASS_CODE,
                revision: HOST_BRIDGE_REVISION,
                subsystem_vendor: 0,
                subsystem: 0,
            },
            0,
            Vec::new(),
        )
    }

    /// The first NVMe storage endpoint at `00:01.0`. Capability chain: MSI-X ->
    /// Power Management -> PCI Express.
    pub(crate) fn nvme() -> Self {
        let msix = MsixCapability::new(
            NVME_MSIX_VECTOR_COUNT,
            0,
            NVME_MSIX_TABLE_OFFSET,
            NVME_MSIX_PBA_OFFSET,
        );
        let mut pm_cap = PM_CAP_BYTES;
        pm_cap[1] = NVME_PCIE_CAP_OFFSET;
        let mut function = Self::endpoint(
            Identity {
                bdf: NVME_BDF,
                vendor: NVME_VENDOR_ID,
                device: NVME_DEVICE_ID,
                class: NVME_CLASS_CODE,
                revision: NVME_REVISION,
                subsystem_vendor: NVME_SUBSYSTEM_VENDOR_ID,
                subsystem: NVME_SUBSYSTEM_ID,
            },
            NVME_MSIX_CAP_OFFSET,
            at(NVME_MSIX_CAP_OFFSET, &msix.to_bytes(NVME_PM_CAP_OFFSET))
                .chain(at(NVME_PM_CAP_OFFSET, &pm_cap))
                .chain(at(NVME_PCIE_CAP_OFFSET, &XHCI_PCIE_CAP_BYTES))
                .collect(),
        );
        // EDK2's NvmExpressDxe refuses a 32-bit BAR0. The read-only type bits
        // must also show in an unprogrammed BAR, so it reads 0x4.
        let (mut bar0, bar1) = Bar::memory64(NVME_BAR0_SIZE);
        bar0.value = bar0.type_bits;
        function.bars[0] = bar0;
        function.bars[1] = bar1;
        function
    }

    /// Virtio block installer-media endpoint at `00:03.0`.
    pub(crate) fn virtio_blk() -> Self {
        let mut function = Self::virtio(
            Identity {
                bdf: VIRTIO_BLK_BDF,
                vendor: VIRTIO_BLK_VENDOR_ID,
                device: VIRTIO_BLK_DEVICE_ID,
                class: VIRTIO_BLK_CLASS_CODE,
                revision: VIRTIO_BLK_REVISION,
                subsystem_vendor: VIRTIO_BLK_SUBSYSTEM_VENDOR_ID,
                subsystem: VIRTIO_BLK_SUBSYSTEM_ID,
            },
            VIRTIO_BLK_BAR1_SIZE,
            VIRTIO_BLK_BAR4_SIZE,
            VIRTIO_BLK_MSIX_CAP_OFFSET,
            MsixCapability::new(
                VIRTIO_BLK_MSIX_VECTOR_COUNT,
                1,
                VIRTIO_BLK_MSIX_TABLE_OFFSET,
                VIRTIO_BLK_MSIX_PBA_OFFSET,
            ),
            None,
        );
        function.bars[0] = Bar::io(VIRTIO_BLK_BAR0_SIZE);
        function
    }

    /// Modern-only virtio network endpoint at `00:04.0`.
    pub(crate) fn virtio_net() -> Self {
        Self::virtio(
            Identity {
                bdf: VIRTIO_NET_BDF,
                vendor: VIRTIO_NET_VENDOR_ID,
                device: VIRTIO_NET_DEVICE_ID,
                class: VIRTIO_NET_CLASS_CODE,
                revision: VIRTIO_NET_REVISION,
                subsystem_vendor: VIRTIO_NET_SUBSYSTEM_VENDOR_ID,
                subsystem: VIRTIO_NET_SUBSYSTEM_ID,
            },
            VIRTIO_NET_BAR1_SIZE,
            VIRTIO_NET_BAR4_SIZE,
            VIRTIO_NET_MSIX_CAP_OFFSET,
            MsixCapability::new(
                VIRTIO_NET_MSIX_VECTOR_COUNT,
                1,
                VIRTIO_NET_MSIX_TABLE_OFFSET,
                VIRTIO_NET_MSIX_PBA_OFFSET,
            ),
            None,
        )
    }

    /// Modern-only virtio GPU endpoint at `00:05.0`.
    pub(crate) fn virtio_gpu(host_visible_bar_size: Option<u64>, pci_device_id: u16) -> Self {
        let mut function = Self::virtio(
            Identity {
                bdf: VIRTIO_GPU_BDF,
                vendor: VIRTIO_GPU_VENDOR_ID,
                device: pci_device_id,
                class: VIRTIO_GPU_CLASS_CODE,
                revision: VIRTIO_GPU_REVISION,
                subsystem_vendor: VIRTIO_GPU_SUBSYSTEM_VENDOR_ID,
                subsystem: VIRTIO_GPU_SUBSYSTEM_ID,
            },
            VIRTIO_GPU_BAR1_SIZE,
            VIRTIO_GPU_BAR4_SIZE,
            VIRTIO_GPU_MSIX_CAP_OFFSET,
            MsixCapability::new(
                VIRTIO_GPU_MSIX_VECTOR_COUNT,
                1,
                VIRTIO_GPU_MSIX_TABLE_OFFSET,
                VIRTIO_GPU_MSIX_PBA_OFFSET,
            ),
            host_visible_bar_size.map(|size| (VIRTIO_GPU_SHM_ID_HOST_VISIBLE, 2, size)),
        );
        // Last in the chain: a VM saved without it restores a chain that ends before it.
        function.set_capability_byte(
            u16::from(VIRTIO_GPU_MSIX_CAP_OFFSET) + 1,
            VIRTIO_GPU_PM_CAP_OFFSET,
        );
        function
            .cap_bytes
            .extend(at(VIRTIO_GPU_PM_CAP_OFFSET, &PM_CAP_BYTES));
        if let Some(size) = host_visible_bar_size {
            let size = u32::try_from(size).expect("the host-visible BAR is below 4 GiB");
            let (mut bar2, bar3) = Bar::memory64_prefetchable(size);
            // The type bits show even in an unprogrammed BAR; without them the
            // firmware skips the 64-bit pair and never gives it an address.
            bar2.value = bar2.type_bits;
            function.bars[2] = bar2;
            function.bars[3] = bar3;
        }
        function
    }

    /// Modern-only virtio console endpoint at `00:06.0`.
    pub(crate) fn virtio_console() -> Self {
        Self::virtio(
            Identity {
                bdf: VIRTIO_CONSOLE_BDF,
                vendor: VIRTIO_CONSOLE_VENDOR_ID,
                device: VIRTIO_CONSOLE_DEVICE_ID,
                class: VIRTIO_CONSOLE_CLASS_CODE,
                revision: VIRTIO_CONSOLE_REVISION,
                subsystem_vendor: VIRTIO_CONSOLE_SUBSYSTEM_VENDOR_ID,
                subsystem: VIRTIO_CONSOLE_SUBSYSTEM_ID,
            },
            VIRTIO_CONSOLE_BAR1_SIZE,
            VIRTIO_CONSOLE_BAR4_SIZE,
            VIRTIO_CONSOLE_MSIX_CAP_OFFSET,
            MsixCapability::new(
                VIRTIO_CONSOLE_MSIX_VECTOR_COUNT,
                1,
                VIRTIO_CONSOLE_MSIX_TABLE_OFFSET,
                VIRTIO_CONSOLE_MSIX_PBA_OFFSET,
            ),
            None,
        )
    }

    /// Modern-only virtio-fs endpoint at `00:09.0`.
    pub(crate) fn virtio_fs() -> Self {
        Self::virtio(
            Identity {
                bdf: VIRTIO_FS_BDF,
                vendor: VIRTIO_CONSOLE_VENDOR_ID,
                device: VIRTIO_FS_DEVICE_ID,
                class: VIRTIO_FS_CLASS_CODE,
                revision: VIRTIO_CONSOLE_REVISION,
                subsystem_vendor: VIRTIO_CONSOLE_SUBSYSTEM_VENDOR_ID,
                subsystem: VIRTIO_CONSOLE_SUBSYSTEM_ID,
            },
            VIRTIO_CONSOLE_BAR1_SIZE,
            VIRTIO_CONSOLE_BAR4_SIZE,
            VIRTIO_CONSOLE_MSIX_CAP_OFFSET,
            MsixCapability::new(
                VIRTIO_FS_MSIX_VECTOR_COUNT,
                1,
                VIRTIO_FS_MSIX_TABLE_OFFSET,
                VIRTIO_FS_MSIX_PBA_OFFSET,
            ),
            None,
        )
    }

    pub(crate) fn xhci() -> Self {
        let msix = MsixCapability::new(
            XHCI_MSIX_VECTOR_COUNT,
            0,
            XHCI_MSIX_TABLE_OFFSET,
            XHCI_MSIX_PBA_OFFSET,
        );
        let mut function = Self::endpoint(
            Identity {
                bdf: XHCI_BDF,
                vendor: XHCI_VENDOR_ID,
                device: XHCI_DEVICE_ID,
                class: XHCI_CLASS_CODE,
                revision: XHCI_REVISION,
                subsystem_vendor: XHCI_SUBSYSTEM_VENDOR_ID,
                subsystem: XHCI_SUBSYSTEM_ID,
            },
            XHCI_MSIX_CAP_OFFSET,
            at(XHCI_MSIX_CAP_OFFSET, &msix.to_bytes(XHCI_PCIE_CAP_OFFSET))
                .chain(at(XHCI_PCIE_CAP_OFFSET, &XHCI_PCIE_CAP_BYTES))
                .collect(),
        );
        (function.bars[0], function.bars[1]) = Bar::memory64(XHCI_BAR0_SIZE);
        function
    }

    pub(crate) fn hda() -> Self {
        let mut function = Self::endpoint(
            Identity {
                bdf: HDA_BDF,
                vendor: HDA_VENDOR_ID,
                device: HDA_DEVICE_ID,
                class: HDA_CLASS_CODE,
                revision: HDA_REVISION,
                subsystem_vendor: HDA_SUBSYSTEM_VENDOR_ID,
                subsystem: HDA_SUBSYSTEM_ID,
            },
            HDA_MSI_CAP_OFFSET,
            at(HDA_MSI_CAP_OFFSET, &HDA_MSI_CAP_BYTES).collect(),
        );
        function.bars[0] = Bar::memory32(HDA_BAR0_SIZE);
        function
    }
}
