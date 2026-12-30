//! `virt`-compatible machine model — the single source of truth for BridgeVM's
//! Windows HVF guest platform (Path A, see
//! `docs/decisions/hvf-windows-engine-strategy.md`).
//!
//! Addresses and interrupt numbers are BridgeVM's declared guest ABI. Device
//! behavior is implemented from the governing Arm, PCI, TCG, UEFI, ACPI,
//! Devicetree, and OASIS virtio specifications listed in
//! `docs/reference/bridgevm-virt-platform.md`. Compatibility differences are
//! enumerated in
//! `docs/machine-contract/qemu-virt-deviations.json`.
//! The legacy probe harness in `lib.rs` uses a different, colliding map
//! (`docs/reference/hvf-windows-platform-contract-gap.md`); build new platform code here.
//!
//! Pure data + logic — no Hypervisor.framework calls, so it builds and tests on
//! any host.

/// A guest-physical address range `[base, base + size)`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Region {
    pub base: u64,
    pub size: u64,
}

impl Region {
    pub const fn new(base: u64, size: u64) -> Self {
        Self { base, size }
    }
    /// Exclusive end address.
    pub const fn end(&self) -> u64 {
        self.base + self.size
    }
    pub const fn contains(&self, addr: u64) -> bool {
        addr >= self.base && addr < self.end()
    }
    /// True if the two ranges share any address (zero-size ranges never overlap).
    pub const fn overlaps(&self, other: &Region) -> bool {
        self.size != 0 && other.size != 0 && self.base < other.end() && other.base < self.end()
    }
}

// ---- Memory map (`virt`-compatible, GICv3) ---------------------------------

/// pflash: two 64 MiB banks (code + vars) at the very bottom of the address space.
pub const FLASH: Region = Region::new(0x0, 0x0800_0000);
/// pflash bank 0 — firmware code (secure+TPM2 EDK2 by default), read-only.
pub const FLASH_CODE: Region = Region::new(0x0, 0x0400_0000);
/// pflash bank 1 — UEFI variable store (`edk2-arm-vars.fd`), writable.
pub const FLASH_VARS: Region = Region::new(0x0400_0000, 0x0400_0000);

/// GICv3 distributor (`0x10000` at `0x10000` alignment), accepted by `hv_gic`.
pub const GIC_DIST: Region = Region::new(0x0800_0000, 0x0001_0000);
/// Contract MSI slot. Apple `hv_gic` exposes this placement as a
/// GICv2m-compatible MSI frame (`GICM_TYPER` @ 0x8, `SET_SPI_NSR` @ 0x40)
/// rather than a guest-visible architectural ITS/LPI block.
pub const GIC_ITS: Region = Region::new(0x0808_0000, 0x0002_0000);
/// MSI frame register aperture consumed by Apple `hv_gic`.
pub const GIC_MSI_FRAME: Region = Region::new(GIC_ITS.base, 0x1000);
/// First absolute GIC INTID reserved for message-signalled PCI interrupts.
///
/// Apple `hv_gic_set_spi` rejects any INTID inside the configured MSI range, so
/// keep this above every DT-advertised legacy SPI (currently virtio-mmio slot 31
/// ends at absolute INTID 79).
pub const GIC_MSI_INTID_BASE: u32 = 128;
/// Number of message-signalled SPI INTIDs exposed through the MSI frame.
pub const GIC_MSI_INTID_COUNT: u32 = 64;
/// GICv3 redistributor window at the contract address accepted by `hv_gic`.
/// Apple's
/// `redistributor_region_size` (`0x0200_0000`) is the *maximum* supported (≈256
/// CPUs), not a required reservation; the `0xF6_0000` window here holds up to
/// [`MAX_CPUS`] redistributor frames, which is plenty.
pub const GIC_REDIST: Region = Region::new(0x080A_0000, 0x00F6_0000);

/// PL011 UART (firmware/OS serial console).
pub const UART: Region = Region::new(0x0900_0000, 0x1000);
/// PL031 real-time clock.
pub const RTC: Region = Region::new(0x0901_0000, 0x1000);
/// `fw_cfg` — the ACPI/SMBIOS/boot-order/kernel handoff keystone (see [`crate::fwcfg`]).
pub const FW_CFG: Region = Region::new(0x0902_0000, 0x18);
/// PL061 GPIO controller.
pub const GPIO: Region = Region::new(0x0903_0000, 0x1000);
/// ACPI Generic Event Device (`ACPI0013`) event selector, QEMU virt's
/// `VIRT_ACPI_GED` slot. One 32-bit read-to-clear register; see
/// [`crate::acpi_ged`].
pub const ACPI_GED: Region = Region::new(0x0908_0000, 0x4);
/// The Mac's battery and AC adapter as read-only registers for the DSDT's
/// `BAT0`/`ADP0` methods; see [`crate::host_power`]. A BridgeVM slot past QEMU
/// virt's last one in this block (`VIRT_SECURE_GPIO`, 0x090B_0000); unmapped
/// when the VM has no battery.
pub const HOST_POWER: Region = Region::new(0x090C_0000, 0x1000);

/// Size of a single virtio-mmio transport slot.
pub const VIRTIO_MMIO_SLOT_SIZE: u64 = 0x200;
/// Number of virtio-mmio slots in the BridgeVM guest contract.
pub const VIRTIO_MMIO_COUNT: u64 = 32;
/// virtio-mmio transport array.
pub const VIRTIO_MMIO: Region = Region::new(0x0A00_0000, VIRTIO_MMIO_SLOT_SIZE * VIRTIO_MMIO_COUNT);

/// TPM 2.0 TIS/FIFO localities in the platform-bus aperture. The first five
/// 4 KiB localities form BridgeVM's stable Windows-visible contract.
pub const TPM_TIS: Region = Region::new(0x0C00_0000, 0x5000);
/// TPM Physical Presence Interface shared-memory page. The first implementation
/// reserves the contract address immediately after the TIS localities;
/// AML/PPI semantics are a separate gate from basic TPM enumeration.
pub const TPM_PPI: Region = Region::new(0x0C00_5000, 0x400);

/// PCIe ECAM config space (`pci-host-ecam-generic`), buses 0..=0xff.
pub const PCIE_ECAM: Region = Region::new(0x40_1000_0000, 0x1000_0000);
/// PCIe port I/O window.
pub const PCIE_PIO: Region = Region::new(0x3EFF_0000, 0x1_0000);
/// PCIe 32-bit MMIO window (BAR space below 4 GiB).
pub const PCIE_MMIO_32: Region = Region::new(0x1000_0000, 0x2EFF_0000);
/// PCIe 64-bit MMIO window (high BAR space).
pub const PCIE_MMIO_64: Region = Region::new(0x80_0000_0000, 0x80_0000_0000);
/// Non-prefetchable half of the PCIe high-MMIO window.  Firmware/OS PCI
/// allocators must see this separately from the prefetchable aperture: a
/// prefetchable BAR cannot legally be placed in a non-prefetchable root window.
pub const PCIE_MMIO_64_NON_PREFETCH: Region = Region::new(PCIE_MMIO_64.base, PCIE_MMIO_64.size / 2);
/// Prefetchable half of the PCIe high-MMIO window.  virtio-gpu BAR2 (the
/// host-visible shared-memory BAR) is a 64-bit prefetchable BAR and is allocated
/// from this aperture.
pub const PCIE_MMIO_64_PREFETCH: Region =
    Region::new(PCIE_MMIO_64_NON_PREFETCH.end(), PCIE_MMIO_64.size / 2);

/// Base of system RAM. The only address the legacy probe map already gets right.
pub const RAM_BASE: u64 = 0x4000_0000;

// ---- Interrupt map ----------------------------------------------------------

/// GIC SPI `n` maps to INTID `n + 32`.
pub const SPI_OFFSET: u32 = 32;
/// Convert a GIC SPI number to its absolute INTID.
pub const fn spi_to_intid(spi: u32) -> u32 {
    spi + SPI_OFFSET
}

/// PL011 UART → SPI 1.
pub const SPI_UART: u32 = 1;
/// PL031 RTC → SPI 2.
pub const SPI_RTC: u32 = 2;
/// PCIe legacy INTA → SPI 3 (INTB=4, INTC=5, INTD=6, swizzled per device).
pub const SPI_PCIE_INTA: u32 = 3;
/// PL061 GPIO → SPI 7.
pub const SPI_GPIO: u32 = 7;
/// ACPI Generic Event Device → SPI 9 (QEMU virt's GED line).
pub const SPI_ACPI_GED: u32 = 9;
/// First virtio-mmio slot → SPI 16; slot `i` → SPI `16 + i`.
pub const SPI_VIRTIO_MMIO_BASE: u32 = 16;

/// SPI for virtio-mmio slot `i`.
pub const fn virtio_mmio_spi(i: u32) -> u32 {
    SPI_VIRTIO_MMIO_BASE + i
}

// Arch timer / PMU per-CPU PPIs (device-tree interrupt type 1).
/// Secure EL1 physical timer.
pub const PPI_TIMER_SECURE: u32 = 13;
/// Non-secure EL1 physical timer.
pub const PPI_TIMER_NONSEC: u32 = 14;
/// EL1 virtual timer.
pub const PPI_TIMER_VIRT: u32 = 11;
/// EL2 hypervisor timer.
pub const PPI_TIMER_HYP: u32 = 10;
/// GIC maintenance for an EL2 guest (HV_GIC_INT_MAINTENANCE, INTID 25).
pub const PPI_GIC_MAINTENANCE: u32 = 9;
/// PMU overflow interrupt.
pub const PPI_PMU: u32 = 7;

// ---- GICv3 sizing -----------------------------------------------------------

/// Per-CPU GICv3 redistributor stride (RD_base + SGI_base = 2 × 64 KiB).
pub const GICV3_REDIST_STRIDE: u64 = 0x2_0000;
/// Maximum CPUs the [`GIC_REDIST`] window can host.
pub const MAX_CPUS: u64 = GIC_REDIST.size / GICV3_REDIST_STRIDE;

/// Whether `cpu_count` redistributors fit in the redistributor window.
pub const fn redist_fits(cpu_count: u64) -> bool {
    cpu_count <= MAX_CPUS
}

/// Linear MPIDR affinity for `cpu` (Aff0 = 0..15, Aff1 = group of 16).
pub const fn cpu_mpidr(cpu: u64) -> u64 {
    let a0 = cpu % 16;
    let a1 = cpu / 16;
    (a1 << 8) | a0
}

// ---- Helpers & validation ---------------------------------------------------

/// MMIO region for virtio-mmio slot `i` (panics if `i >= VIRTIO_MMIO_COUNT`).
pub fn virtio_mmio_slot(i: u64) -> Region {
    assert!(i < VIRTIO_MMIO_COUNT, "virtio-mmio slot {i} out of range");
    Region::new(
        VIRTIO_MMIO.base + i * VIRTIO_MMIO_SLOT_SIZE,
        VIRTIO_MMIO_SLOT_SIZE,
    )
}

/// The fixed MMIO device regions, in ascending base order. RAM is intentionally
/// excluded because it is system memory, not a device aperture.
pub fn mmio_regions() -> [(&'static str, Region); 18] {
    [
        ("flash-code", FLASH_CODE),
        ("flash-vars", FLASH_VARS),
        ("gic-dist", GIC_DIST),
        ("gic-its", GIC_ITS),
        ("gic-redist", GIC_REDIST),
        ("uart", UART),
        ("rtc", RTC),
        ("fw-cfg", FW_CFG),
        ("gpio", GPIO),
        ("acpi-ged", ACPI_GED),
        ("host-power", HOST_POWER),
        ("virtio-mmio", VIRTIO_MMIO),
        ("tpm-tis", TPM_TIS),
        ("tpm-ppi", TPM_PPI),
        ("pcie-mmio-32", PCIE_MMIO_32),
        ("pcie-pio", PCIE_PIO),
        ("pcie-ecam", PCIE_ECAM),
        ("pcie-mmio-64", PCIE_MMIO_64),
    ]
}

/// First overlapping pair among the fixed MMIO regions, if any. A clean machine
/// model returns `None`; this guards against the address collisions documented
/// in `docs/reference/hvf-windows-platform-contract-gap.md`.
pub fn first_overlap() -> Option<(&'static str, &'static str)> {
    let regions = mmio_regions();
    for i in 0..regions.len() {
        for j in (i + 1)..regions.len() {
            if regions[i].1.overlaps(&regions[j].1) {
                return Some((regions[i].0, regions[j].0));
            }
        }
    }
    None
}

/// Name of the fixed MMIO device a guest-physical address falls in, if any.
pub fn device_at(addr: u64) -> Option<&'static str> {
    mmio_regions()
        .into_iter()
        .find(|(_, r)| r.contains(addr))
        .map(|(name, _)| name)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bases_match_the_declared_guest_contract() {
        assert_eq!(FLASH_CODE.base, 0x0);
        assert_eq!(GIC_DIST.base, 0x0800_0000);
        assert_eq!(GIC_ITS.base, 0x0808_0000);
        assert_eq!(GIC_REDIST.base, 0x080A_0000);
        assert_eq!(GIC_REDIST.size, 0x00F6_0000);
        assert_eq!(UART.base, 0x0900_0000);
        assert_eq!(RTC.base, 0x0901_0000);
        assert_eq!(FW_CFG.base, 0x0902_0000);
        assert_eq!(GPIO.base, 0x0903_0000);
        assert_eq!(ACPI_GED, Region::new(0x0908_0000, 4));
        assert_eq!(HOST_POWER, Region::new(0x090C_0000, 0x1000));
        assert_eq!(VIRTIO_MMIO.base, 0x0A00_0000);
        assert_eq!(TPM_TIS.base, 0x0C00_0000);
        assert_eq!(TPM_TIS.size, crate::tpm_tis::MMIO_SIZE);
        assert_eq!(TPM_PPI.base, TPM_TIS.end());
        assert_eq!(PCIE_MMIO_32.base, 0x1000_0000);
        assert_eq!(PCIE_ECAM.base, 0x40_1000_0000);
        assert_eq!(RAM_BASE, 0x4000_0000);
    }

    #[test]
    fn pcie_high_mmio_subwindows_partition_the_full_aperture() {
        assert_eq!(PCIE_MMIO_64_NON_PREFETCH.base, PCIE_MMIO_64.base);
        assert_eq!(PCIE_MMIO_64_NON_PREFETCH.end(), PCIE_MMIO_64_PREFETCH.base);
        assert_eq!(PCIE_MMIO_64_PREFETCH.end(), PCIE_MMIO_64.end());
        assert!(!PCIE_MMIO_64_NON_PREFETCH.overlaps(&PCIE_MMIO_64_PREFETCH));
    }

    #[test]
    fn fw_cfg_region_agrees_with_the_device_model() {
        // The machine map and the fw_cfg device must not drift apart.
        assert_eq!(FW_CFG.base, crate::fwcfg::FW_CFG_MMIO_BASE);
        assert_eq!(FW_CFG.size, crate::fwcfg::FW_CFG_MMIO_SIZE);
    }

    #[test]
    fn flash_is_two_64mib_banks_below_the_gic() {
        assert_eq!(FLASH.size, 0x0800_0000);
        assert_eq!(FLASH_CODE.size, 0x0400_0000);
        assert_eq!(FLASH_VARS.base, 0x0400_0000);
        // Flash ends exactly where the GIC distributor begins (adjacent, no gap).
        assert_eq!(FLASH.end(), GIC_DIST.base);
    }

    #[test]
    fn fixed_mmio_regions_do_not_overlap() {
        assert_eq!(first_overlap(), None, "MMIO regions must not collide");
    }

    #[test]
    fn virtio_mmio_slots_are_contiguous_and_irq_mapped() {
        assert_eq!(virtio_mmio_slot(0).base, 0x0A00_0000);
        assert_eq!(virtio_mmio_slot(1).base, 0x0A00_0200);
        assert_eq!(virtio_mmio_slot(31).base, 0x0A00_3E00);
        assert_eq!(virtio_mmio_slot(31).end(), VIRTIO_MMIO.end());
        // Slot 0 → SPI 16 → INTID 48 (matches the reference DTS).
        assert_eq!(virtio_mmio_spi(0), 16);
        assert_eq!(spi_to_intid(virtio_mmio_spi(0)), 48);
        assert_eq!(spi_to_intid(virtio_mmio_spi(31)), 79);
    }

    #[test]
    fn spi_to_intid_matches_known_lines() {
        assert_eq!(spi_to_intid(SPI_UART), 33);
        assert_eq!(spi_to_intid(SPI_RTC), 34);
        assert_eq!(spi_to_intid(SPI_PCIE_INTA), 35);
        assert_eq!(spi_to_intid(SPI_GPIO), 39);
        assert_eq!(spi_to_intid(SPI_ACPI_GED), 41);
    }

    #[test]
    fn msi_intid_range_does_not_overlap_legacy_spis() {
        let msi_start = GIC_MSI_INTID_BASE;
        let msi_end = GIC_MSI_INTID_BASE + GIC_MSI_INTID_COUNT;
        let legacy_intids = [
            spi_to_intid(SPI_UART),
            spi_to_intid(SPI_RTC),
            spi_to_intid(SPI_PCIE_INTA),
            spi_to_intid(SPI_PCIE_INTA + 1),
            spi_to_intid(SPI_PCIE_INTA + 2),
            spi_to_intid(SPI_PCIE_INTA + 3),
            spi_to_intid(SPI_GPIO),
            spi_to_intid(SPI_ACPI_GED),
            spi_to_intid(virtio_mmio_spi(0)),
            spi_to_intid(virtio_mmio_spi((VIRTIO_MMIO_COUNT - 1) as u32)),
        ];
        for intid in legacy_intids {
            assert!(
                intid < msi_start || intid >= msi_end,
                "legacy INTID {intid} overlaps MSI range {msi_start}..{msi_end}"
            );
        }
    }

    #[test]
    fn redistributor_window_sizes_match_gicv3() {
        // 0xf60000 / 0x20000 per-CPU stride = 123 CPUs (well within Apple's max).
        assert_eq!(MAX_CPUS, 123);
        assert!(redist_fits(1));
        assert!(redist_fits(123));
        assert!(!redist_fits(124));
    }

    #[test]
    fn cpu_mpidr_uses_linear_affinity() {
        assert_eq!(cpu_mpidr(0), 0);
        assert_eq!(cpu_mpidr(1), 1);
        assert_eq!(cpu_mpidr(16), 0x100);
        assert_eq!(0x8000_0000 | cpu_mpidr(0), 0x8000_0000);
    }

    #[test]
    fn device_lookup_resolves_addresses() {
        assert_eq!(device_at(UART.base), Some("uart"));
        assert_eq!(device_at(ACPI_GED.base), Some("acpi-ged"));
        assert_eq!(device_at(ACPI_GED.end()), None);
        assert_eq!(device_at(HOST_POWER.base + 0x24), Some("host-power"));
        assert_eq!(device_at(FW_CFG.base + 0x8), Some("fw-cfg"));
        assert_eq!(device_at(0x0A00_3E10), Some("virtio-mmio"));
        assert_eq!(device_at(TPM_TIS.base + 0x24), Some("tpm-tis"));
        assert_eq!(device_at(TPM_PPI.base + 0x15a), Some("tpm-ppi"));
        assert_eq!(device_at(PCIE_MMIO_64.base), Some("pcie-mmio-64"));
        // A hole between GPIO and the virtio block resolves to nothing.
        assert_eq!(device_at(0x0905_0000), None);
    }

    #[test]
    fn legacy_device_window_collides_with_pcie_mmio_32() {
        // The legacy probe map put its device window at 0x1000_0000, which is the
        // PCIe 32-bit MMIO window here — a documented reason that map cannot host
        // stock firmware. Lock the PCIe base so a future edit cannot silently
        // reintroduce the overlap.
        const LEGACY_DEVICE_MMIO_IPA: u64 = 0x1000_0000;
        assert_eq!(PCIE_MMIO_32.base, LEGACY_DEVICE_MMIO_IPA);
    }
}
