use super::*;
use crate::machine;
use std::sync::Mutex;
use std::sync::OnceLock;

/// Build a raw ECAM offset for a (bus, dev, fn, reg) tuple, the way the run
/// loop derives it from a guest fault address minus the window base.
fn ecam_offset(bus: u8, dev: u8, func: u8, reg: u16) -> u64 {
    (u64::from(bus) << SHIFT_BUS)
        | (u64::from(dev) << SHIFT_DEV)
        | (u64::from(func) << SHIFT_FN)
        | u64::from(reg)
}

fn bdf_ecam_offset(bdf: (u8, u8, u8), reg: u16) -> u64 {
    ecam_offset(bdf.0, bdf.1, bdf.2, reg)
}

fn read_config_bytes(ecam: &PcieEcam, bdf: (u8, u8, u8), len: usize) -> Vec<u8> {
    (0..len)
        .map(|reg| {
            u8::try_from(ecam.cfg_read(bdf_ecam_offset(bdf, reg as u16), 1))
                .expect("single-byte config read fits in u8")
        })
        .collect()
}

fn find_vendor_cfg_type(ecam: &PcieEcam, bdf: (u8, u8, u8), cfg_type: u8) -> Option<u16> {
    let mut cap = ecam.cfg_read(bdf_ecam_offset(bdf, REG_CAP_PTR), 1) as u8;
    for _ in 0..32 {
        if cap == 0 {
            return None;
        }
        let cap_id = ecam.cfg_read(bdf_ecam_offset(bdf, u16::from(cap)), 1) as u8;
        let next = ecam.cfg_read(bdf_ecam_offset(bdf, u16::from(cap) + 1), 1) as u8;
        if cap_id == 0x09
            && ecam.cfg_read(bdf_ecam_offset(bdf, u16::from(cap) + 3), 1) as u8 == cfg_type
        {
            return Some(u16::from(cap));
        }
        cap = next;
    }
    None
}

fn cap_chain_contains_vendor_cfg_type(ecam: &PcieEcam, bdf: (u8, u8, u8), cfg_type: u8) -> bool {
    find_vendor_cfg_type(ecam, bdf, cfg_type).is_some()
}

fn with_hostmem_mib_env<R>(value: &str, f: impl FnOnce() -> R) -> R {
    static LOCK: OnceLock<Mutex<()>> = OnceLock::new();
    let _guard = LOCK.get_or_init(|| Mutex::new(())).lock().unwrap();
    let previous = std::env::var_os("BRIDGEVM_VIRTIO_GPU_HOSTMEM_MIB");
    std::env::set_var("BRIDGEVM_VIRTIO_GPU_HOSTMEM_MIB", value);
    let result = f();
    match previous {
        Some(previous) => std::env::set_var("BRIDGEVM_VIRTIO_GPU_HOSTMEM_MIB", previous),
        None => std::env::remove_var("BRIDGEVM_VIRTIO_GPU_HOSTMEM_MIB"),
    }
    result
}

#[test]
fn ecam_offset_decodes_into_bdf_reg() {
    let off = ecam_offset(0x12, 0x1a, 0x5, 0x3c);
    let addr = CfgAddr::from_ecam_offset(off);
    assert_eq!(addr.bus, 0x12);
    assert_eq!(addr.device, 0x1a);
    assert_eq!(addr.function, 0x5);
    assert_eq!(addr.reg, 0x3c);
    assert_eq!(addr.bdf(), (0x12, 0x1a, 0x5));
}

#[test]
fn empty_slot_reads_all_ones() {
    let ecam = PcieEcam::new();
    assert_eq!(ecam.cfg_read(ecam_offset(0, 4, 0, 0x00), 4), NO_DEVICE);
    assert_eq!(ecam.cfg_read(ecam_offset(0, 4, 0, 0x00), 2), 0xFFFF);
    assert_eq!(ecam.cfg_read(ecam_offset(0, 4, 0, 0x00), 1), 0xFF);
    // A different function of device 0 is also empty.
    assert_eq!(ecam.cfg_read(ecam_offset(0, 0, 1, 0x00), 4), NO_DEVICE);
    // A non-zero bus is empty.
    assert_eq!(ecam.cfg_read(ecam_offset(1, 0, 0, 0x00), 4), NO_DEVICE);
}

#[test]
fn boot_media_given_bars_when_command_bits_change_then_pio_and_mmio_decode_separately() {
    let mut ecam = PcieEcam::new();
    let (bus, dev, func) = VIRTIO_BLK_BDF;
    let bar0 = ecam_offset(bus, dev, func, REG_BAR0);
    let bar4 = ecam_offset(bus, dev, func, REG_BAR0 + 4 * 4);
    let cmd = ecam_offset(bus, dev, func, REG_COMMAND_STATUS);
    let pio_base = 0xC000;
    let mmio_base = machine::PCIE_MMIO_32.base + 0x1_0000;

    // Given: firmware programmed both BAR0 PIO and BAR4 MMIO bases.
    ecam.cfg_write(bar0, 4, pio_base);
    ecam.cfg_write(bar4, 4, mmio_base);
    assert_eq!(ecam.pio_target(pio_base), None);
    assert_eq!(ecam.mmio_target(mmio_base), None);

    // When: only I/O space is enabled, only BAR0 decodes.
    ecam.cfg_write(cmd, 2, u64::from(CMD_IO_SPACE));
    assert_eq!(
        ecam.pio_target(pio_base),
        Some(PciePioTarget {
            bdf: VIRTIO_BLK_BDF,
            bar_index: 0,
            offset: 0,
        })
    );
    assert_eq!(ecam.mmio_target(mmio_base), None);

    // When: only memory space is enabled, only BAR4 decodes.
    ecam.cfg_write(cmd, 2, u64::from(CMD_MEMORY_SPACE | CMD_BUS_MASTER));
    assert_eq!(ecam.pio_target(pio_base), None);
    assert_eq!(
        ecam.mmio_target(mmio_base),
        Some(PcieMmioTarget {
            bdf: VIRTIO_BLK_BDF,
            bar_index: 4,
            offset: 0,
        })
    );
}

#[test]
fn retired_gpu_bar_store_requires_a_reset_device_and_unmapped_page() {
    use crate::platform_virt::VirtPlatform;
    use crate::virtio_gpu::VirtioPciGpu;
    use crate::virtio_gpu_3d::MockBackend;
    use std::sync::Arc;

    with_hostmem_mib_env("512", || {
        let mut platform = VirtPlatform::new(crate::dtb::VirtFdtConfig::default());
        platform.pcie = PcieEcam::new_with_config(PcieEcamConfig {
            virtio_gpu_present: true,
            virtio_gpu_3d_enabled: true,
            ..PcieEcamConfig::default()
        });
        platform.virtio_gpu = Some(VirtioPciGpu::with_3d_backend(
            1280,
            800,
            Box::new(Arc::new(Mutex::new(MockBackend::new_venus()))),
        ));
        let bar2 = machine::PCIE_MMIO_64.end() - 512 * 1024 * 1024;
        let program_bar2 = |ecam: &mut PcieEcam, base: u64| {
            ecam.cfg_write(
                bdf_ecam_offset(VIRTIO_GPU_BDF, REG_BAR0 + 8),
                4,
                base & 0xffff_ffff,
            );
            ecam.cfg_write(
                bdf_ecam_offset(VIRTIO_GPU_BDF, REG_BAR0 + 12),
                4,
                base >> 32,
            );
        };
        program_bar2(&mut platform.pcie, bar2);

        // The fault observed after the Windows DWM ring was unmapped at reset.
        const SYNDROME: u64 = 0x9200_0046;
        const STORE: u32 = 0xad00_0400;
        const VA: u64 = 0x01e6_1a33_9814;
        const IPA: u64 = 0x00ff_f02c_9814;
        let ignore = |platform: &VirtPlatform, word, va, ipa| {
            platform.can_ignore_reset_gpu_bar2_store(SYNDROME, word, va, ipa, |register| {
                (register == 0).then_some(va)
            })
        };
        let dev = platform.virtio_gpu.as_mut().unwrap();
        dev.gpu.pci.status = 15;
        assert!(!ignore(&platform, STORE, VA, IPA));

        let gpu_command = bdf_ecam_offset(VIRTIO_GPU_BDF, REG_COMMAND_STATUS);
        platform
            .pcie
            .cfg_write(gpu_command, 2, u64::from(CMD_MEMORY_SPACE));
        assert!(!ignore(&platform, STORE, VA, IPA));
        platform.virtio_gpu.as_mut().unwrap().reset_runtime_state();
        // A secondary vCPU may fault after reset, before PCI decode is disabled.
        // An ordinary store to the empty BAR2 already succeeds in this window.
        use crate::platform_virt::{FlatGuestRam, MmioOp, MmioOutcome};
        assert_eq!(platform.pcie_mmio_target(IPA).unwrap().bar_index, 2);
        assert_eq!(
            platform.on_mmio(
                IPA,
                MmioOp::Write { size: 4, value: 1 },
                &mut FlatGuestRam::new(machine::RAM_BASE, 0),
            ),
            MmioOutcome::WriteAck
        );
        assert!(ignore(&platform, STORE, VA, IPA));
        // Windows disables GPU memory decoding after it resets the device.
        platform.pcie.cfg_write(gpu_command, 2, 0x400);
        assert_eq!(platform.pcie_mmio_target(IPA), None);
        assert!(ignore(&platform, STORE, VA, IPA));
        assert!(platform.can_ignore_reset_gpu_bar2_store(
            SYNDROME,
            0xad3f_0ca2,
            VA + 4,
            IPA + 4,
            |register| (register == 5).then_some(VA + 36),
        ));
        assert!(!ignore(&platform, STORE | (1 << 23), VA, IPA));
        assert!(!ignore(&platform, STORE, VA, IPA + 1));
        assert!(!ignore(&platform, STORE, VA | 0xff0, IPA | 0xff0));
        assert!(!ignore(&platform, STORE, VA, machine::RAM_BASE + 0x814));

        let dev = platform.virtio_gpu.as_mut().unwrap();
        dev.gpu
            .three_d
            .mapped_intervals
            .insert(0x1010_0000, (0x20_1000, 12));
        assert!(!ignore(&platform, STORE, VA, IPA));

        let dev = platform.virtio_gpu.as_mut().unwrap();
        dev.gpu.three_d.mapped_intervals.clear();
        // A different endpoint can claim the former GPU aperture.
        for (reg, size, value) in [
            (REG_BAR0, 4, IPA & 0xffff_ffff),
            (REG_BAR0 + 4, 4, IPA >> 32),
            (REG_COMMAND_STATUS, 2, u64::from(CMD_MEMORY_SPACE)),
        ] {
            platform
                .pcie
                .cfg_write(bdf_ecam_offset(NVME_BDF, reg), size, value);
        }
        assert_eq!(platform.pcie_mmio_target(IPA).unwrap().bdf, NVME_BDF);
        assert!(!ignore(&platform, STORE, VA, IPA));
        // Even if BAR2 also decodes the address, NVMe must still veto the store.
        platform
            .pcie
            .cfg_write(gpu_command, 2, u64::from(CMD_MEMORY_SPACE));
        assert!(!ignore(&platform, STORE, VA, IPA));
        platform.pcie.cfg_write(gpu_command, 2, 0x400);
        let offset = IPA - bar2;
        for base in [0x20_0000_0000, machine::PCIE_MMIO_64_NON_PREFETCH.base] {
            program_bar2(&mut platform.pcie, base);
            let outside_ipa = base + offset;
            assert_eq!(platform.pcie.virtio_gpu_host_visible_bar_base(), Some(base));
            assert_eq!(platform.pcie_mmio_target(outside_ipa), None);
            assert!(!ignore(&platform, STORE, VA, outside_ipa));
        }
    });
}

#[test]
fn virtio_gpu_3d_exposes_prefetchable_bar2_and_host_visible_shm_capability() {
    with_hostmem_mib_env("1024", || {
        let mut ecam = PcieEcam::new_with_config(PcieEcamConfig {
            virtio_gpu_present: true,
            virtio_gpu_3d_enabled: true,
            ..PcieEcamConfig::default()
        });
        let bar2 = bdf_ecam_offset(VIRTIO_GPU_BDF, REG_BAR0 + 4 * 2);
        let bar3 = bdf_ecam_offset(VIRTIO_GPU_BDF, REG_BAR0 + 4 * 3);
        assert_eq!(ecam.cfg_read(bar2, 4), 0x0c);
        assert_eq!(ecam.cfg_read(bar3, 4), 0);
        ecam.cfg_write(bar2, 4, 0xffff_ffff);
        ecam.cfg_write(bar3, 4, 0xffff_ffff);
        assert_eq!(ecam.cfg_read(bar2, 4), 0xc000_000c);
        assert_eq!(ecam.cfg_read(bar3, 4), 0xffff_ffff);
        assert_eq!(
            ecam.virtio_gpu_host_visible_bar_size(),
            Some(VIRTIO_GPU_HOSTMEM_DEFAULT_SIZE)
        );

        let high_base = machine::PCIE_MMIO_64.base;
        ecam.cfg_write(bar2, 4, high_base & 0xffff_ffff);
        ecam.cfg_write(bar3, 4, high_base >> 32);
        assert_eq!(ecam.virtio_gpu_host_visible_bar_base(), Some(high_base));

        // Windows places this 64 MiB BAR at the top of the 40-bit root
        // aperture.  Its low dword equals the sizing mask, but it is still
        // a programmed address once the all-ones probe has ended.
        let top_base = machine::PCIE_MMIO_64.end() - VIRTIO_GPU_HOSTMEM_DEFAULT_SIZE;
        ecam.cfg_write(bar2, 4, top_base & 0xffff_ffff);
        ecam.cfg_write(bar3, 4, top_base >> 32);
        assert_eq!(ecam.virtio_gpu_host_visible_bar_base(), Some(top_base));

        let cap = find_vendor_cfg_type(&ecam, VIRTIO_GPU_BDF, 8).expect("shared-memory cap");
        assert_eq!(
            ecam.cfg_read(bdf_ecam_offset(VIRTIO_GPU_BDF, cap + 2), 1),
            24
        );
        assert_eq!(
            ecam.cfg_read(bdf_ecam_offset(VIRTIO_GPU_BDF, cap + 4), 1),
            2
        );
        assert_eq!(
            ecam.cfg_read(bdf_ecam_offset(VIRTIO_GPU_BDF, cap + 5), 1),
            u64::from(VIRTIO_GPU_SHM_ID_HOST_VISIBLE)
        );
        assert_eq!(
            ecam.cfg_read(bdf_ecam_offset(VIRTIO_GPU_BDF, cap + 8), 4),
            0
        );
        assert_eq!(
            ecam.cfg_read(bdf_ecam_offset(VIRTIO_GPU_BDF, cap + 12), 4),
            VIRTIO_GPU_HOSTMEM_DEFAULT_SIZE & 0xffff_ffff
        );
        assert_eq!(
            ecam.cfg_read(bdf_ecam_offset(VIRTIO_GPU_BDF, cap + 16), 4),
            0
        );
        assert_eq!(
            ecam.cfg_read(bdf_ecam_offset(VIRTIO_GPU_BDF, cap + 20), 4),
            0
        );
    });
}

#[test]
fn virtio_gpu_3d_with_zero_hostmem_omits_bar2_and_shared_memory_capability() {
    with_hostmem_mib_env("0", || {
        assert_eq!(parse_virtio_gpu_hostmem_size(), 0);
        let mut ecam = PcieEcam::new_with_config(PcieEcamConfig {
            virtio_gpu_present: true,
            virtio_gpu_3d_enabled: true,
            ..PcieEcamConfig::default()
        });
        let before = read_config_bytes(&ecam, VIRTIO_GPU_BDF, 256);
        let bar2 = bdf_ecam_offset(VIRTIO_GPU_BDF, REG_BAR0 + 4 * 2);
        let bar3 = bdf_ecam_offset(VIRTIO_GPU_BDF, REG_BAR0 + 4 * 3);
        ecam.cfg_write(bar2, 4, 0xffff_ffff);
        ecam.cfg_write(bar3, 4, 0xffff_ffff);
        assert_eq!(ecam.cfg_read(bar2, 4), 0);
        assert_eq!(ecam.cfg_read(bar3, 4), 0);
        assert_eq!(ecam.virtio_gpu_host_visible_bar_size(), None);
        assert!(!cap_chain_contains_vendor_cfg_type(
            &ecam,
            VIRTIO_GPU_BDF,
            8
        ));
        assert_eq!(
            before,
            read_config_bytes(&ecam, VIRTIO_GPU_BDF, 256),
            "zero-hostmem BAR2/BAR3 sizing must not mutate config bytes"
        );
    });
}

#[test]
fn xhci_64bit_bar_decodes_high_mmio_after_command_enable() {
    let mut ecam = PcieEcam::new();
    let bar0 = ecam_offset(0, 2, 0, REG_BAR0);
    let bar1 = ecam_offset(0, 2, 0, REG_BAR0 + 4);
    let cmd = ecam_offset(0, 2, 0, REG_COMMAND_STATUS);
    let base = machine::PCIE_MMIO_64.base;

    ecam.cfg_write(bar0, 4, base & 0xffff_ffff);
    ecam.cfg_write(bar1, 4, base >> 32);
    assert_eq!(ecam.mmio_target(base), None);

    ecam.cfg_write(cmd, 2, u64::from(CMD_MEMORY_SPACE | CMD_BUS_MASTER));
    assert_eq!(ecam.mmio_target(base - 1), None);
    assert_eq!(
        ecam.mmio_target(base),
        Some(PcieMmioTarget {
            bdf: XHCI_BDF,
            bar_index: 0,
            offset: 0,
        })
    );
    assert_eq!(
        ecam.mmio_target(base + 0x3fff).map(|target| target.offset),
        Some(0x3fff)
    );
    assert_eq!(ecam.mmio_target(base + u64::from(XHCI_BAR0_SIZE)), None);
}

#[test]
fn mmio_target_mru_hits_same_bar_and_invalidates_on_config_write() {
    let mut ecam = PcieEcam::new();
    let bar0 = ecam_offset(0, 1, 0, REG_BAR0);
    let bar1 = ecam_offset(0, 1, 0, REG_BAR0 + 4);
    let cmd = ecam_offset(0, 1, 0, REG_COMMAND_STATUS);
    let base = machine::PCIE_MMIO_32.base;

    ecam.cfg_write(bar0, 4, base);
    ecam.cfg_write(bar1, 4, 0);
    ecam.cfg_write(cmd, 2, u64::from(CMD_MEMORY_SPACE | CMD_BUS_MASTER));
    assert_eq!(ecam.mmio_mru.get(), None);

    assert_eq!(
        ecam.mmio_target(base),
        Some(PcieMmioTarget {
            bdf: NVME_BDF,
            bar_index: 0,
            offset: 0,
        })
    );
    let cached = ecam.mmio_mru.get().expect("mmio target cache populated");
    assert_eq!(cached.base, base);
    assert_eq!(cached.end, base + u64::from(NVME_BAR0_SIZE));
    assert_eq!(ecam.mmio_target(base - 0x10), None);

    assert_eq!(
        ecam.mmio_target(base + 0x40),
        Some(PcieMmioTarget {
            bdf: NVME_BDF,
            bar_index: 0,
            offset: 0x40,
        })
    );
    assert_eq!(ecam.mmio_mru.get(), Some(cached));

    ecam.cfg_write(cmd, 2, 0);
    assert_eq!(ecam.mmio_mru.get(), None);
    assert_eq!(ecam.mmio_target(base), None);
}

fn every_device() -> PcieEcam {
    PcieEcam::new_with_config(PcieEcamConfig {
        hda_present: true,
        virtio_net_present: true,
        virtio_gpu_present: true,
        second_display_present: true,
        virtio_console_present: true,
        virtio_gpu_3d_enabled: true,
        ..PcieEcamConfig::default()
    })
}

type Dwords = &'static [(u16, u32)];

/// Every non-zero config dword a guest reads after reset, then the BARs after
/// an all-ones sizing probe. Windows binds its drivers to these bytes. The NVMe
/// chain needs its PCI Express capability for EDK2, HDA advertises no INTx pin,
/// and the second display is the same 2D device without the shared-memory BAR.
#[test]
fn config_space_after_reset_and_bar_sizing() {
    const EXPECTED: &[((u8, u8, u8), Dwords, Dwords)] = &[
        ((0, 0, 0), &[(0x00, 0x00081b36), (0x08, 0x06000000)], &[]),
        (
            NVME_BDF,
            &[
                (0x00, 0x00101b36),
                (0x04, 0x00100000),
                (0x08, 0x01080201),
                (0x10, 0x00000004),
                (0x2c, 0x11001af4),
                (0x34, 0x00000040),
                (0x40, 0x00085011),
                (0x44, 0x00002000),
                (0x48, 0x00003000),
                (0x50, 0x00036001),
                (0x54, 0x00000008),
                (0x60, 0x00920010),
                (0x64, 0x00008020),
                (0x6c, 0x00000411),
                (0x70, 0x00110000),
            ],
            &[(0x10, 0xffffc004), (0x14, 0xffffffff)],
        ),
        (
            XHCI_BDF,
            &[
                (0x00, 0x000d1b36),
                (0x04, 0x00100000),
                (0x08, 0x0c033001),
                (0x2c, 0x11001af4),
                (0x34, 0x00000090),
                (0x90, 0x000fa011),
                (0x94, 0x00003000),
                (0x98, 0x00003800),
                (0xa0, 0x00920010),
                (0xa4, 0x00008020),
                (0xac, 0x00000411),
                (0xb0, 0x00110000),
            ],
            &[(0x10, 0xffffc004), (0x14, 0xffffffff)],
        ),
        (
            VIRTIO_BLK_BDF,
            &[
                (0x00, 0x10011af4),
                (0x04, 0x00100000),
                (0x08, 0x01000000),
                (0x2c, 0x00021af4),
                (0x34, 0x00000040),
                (0x40, 0x01105009),
                (0x44, 0x00000004),
                (0x4c, 0x00001000),
                (0x50, 0x02146409),
                (0x54, 0x00000004),
                (0x58, 0x00003000),
                (0x5c, 0x00001000),
                (0x60, 0x00000004),
                (0x64, 0x03107409),
                (0x68, 0x00000004),
                (0x6c, 0x00001000),
                (0x70, 0x00001000),
                (0x74, 0x04108409),
                (0x78, 0x00000004),
                (0x7c, 0x00002000),
                (0x80, 0x00001000),
                (0x84, 0x00010011),
                (0x88, 0x00000001),
                (0x8c, 0x00000801),
            ],
            &[(0x10, 0xffffff81), (0x14, 0xfffff000), (0x20, 0xffffc000)],
        ),
        (
            VIRTIO_NET_BDF,
            &[
                (0x00, 0x10411af4),
                (0x04, 0x00100000),
                (0x08, 0x02000001),
                (0x2c, 0x00401af4),
                (0x34, 0x00000040),
                (0x40, 0x01105009),
                (0x44, 0x00000004),
                (0x4c, 0x00001000),
                (0x50, 0x02146409),
                (0x54, 0x00000004),
                (0x58, 0x00003000),
                (0x5c, 0x00001000),
                (0x60, 0x00000004),
                (0x64, 0x03107409),
                (0x68, 0x00000004),
                (0x6c, 0x00001000),
                (0x70, 0x00001000),
                (0x74, 0x04108409),
                (0x78, 0x00000004),
                (0x7c, 0x00002000),
                (0x80, 0x00001000),
                (0x84, 0x00010011),
                (0x88, 0x00000001),
                (0x8c, 0x00000801),
            ],
            &[(0x14, 0xfffff000), (0x20, 0xffffc000)],
        ),
        (
            VIRTIO_GPU_BDF,
            &[
                (0x00, 0x10501af4),
                (0x04, 0x00100000),
                (0x08, 0x03800001),
                (0x18, 0x0000000c),
                (0x2c, 0x11001af4),
                (0x34, 0x00000040),
                (0x40, 0x01105009),
                (0x44, 0x00000004),
                (0x4c, 0x00001000),
                (0x50, 0x02146409),
                (0x54, 0x00000004),
                (0x58, 0x00003000),
                (0x5c, 0x00001000),
                (0x60, 0x00000004),
                (0x64, 0x03107409),
                (0x68, 0x00000004),
                (0x6c, 0x00001000),
                (0x70, 0x00001000),
                (0x74, 0x04109009),
                (0x78, 0x00000004),
                (0x7c, 0x00002000),
                (0x80, 0x00001000),
                (0x84, 0x0002a811),
                (0x88, 0x00000001),
                (0x8c, 0x00000801),
                (0x90, 0x08188409),
                (0x94, 0x00000102),
                (0x9c, 0x40000000),
                (0xa8, 0x00030001),
                (0xac, 0x00000008),
            ],
            &[
                (0x14, 0xfffff000),
                (0x18, 0xc000000c),
                (0x1c, 0xffffffff),
                (0x20, 0xffffc000),
            ],
        ),
        (
            VIRTIO_CONSOLE_BDF,
            &[
                (0x00, 0x10431af4),
                (0x04, 0x00100000),
                (0x08, 0x07800001),
                (0x2c, 0x11001af4),
                (0x34, 0x00000040),
                (0x40, 0x01105009),
                (0x44, 0x00000004),
                (0x4c, 0x00001000),
                (0x50, 0x02146409),
                (0x54, 0x00000004),
                (0x58, 0x00003000),
                (0x5c, 0x00001000),
                (0x60, 0x00000004),
                (0x64, 0x03107409),
                (0x68, 0x00000004),
                (0x6c, 0x00001000),
                (0x70, 0x00001000),
                (0x74, 0x04108409),
                (0x78, 0x00000004),
                (0x7c, 0x00002000),
                (0x80, 0x00001000),
                (0x84, 0x00050011),
                (0x88, 0x00000001),
                (0x8c, 0x00000801),
            ],
            &[(0x14, 0xfffff000), (0x20, 0xffffc000)],
        ),
        (
            HDA_BDF,
            &[
                (0x00, 0x26688086),
                (0x04, 0x00100000),
                (0x08, 0x04030001),
                (0x2c, 0x11001af4),
                (0x34, 0x00000060),
                (0x60, 0x00800005),
            ],
            &[(0x10, 0xffffc000)],
        ),
        (
            SECOND_DISPLAY_BDF,
            &[
                (0x00, 0x10501af4),
                (0x04, 0x00100000),
                (0x08, 0x03800001),
                (0x2c, 0x11001af4),
                (0x34, 0x00000040),
                (0x40, 0x01105009),
                (0x44, 0x00000004),
                (0x4c, 0x00001000),
                (0x50, 0x02146409),
                (0x54, 0x00000004),
                (0x58, 0x00003000),
                (0x5c, 0x00001000),
                (0x60, 0x00000004),
                (0x64, 0x03107409),
                (0x68, 0x00000004),
                (0x6c, 0x00001000),
                (0x70, 0x00001000),
                (0x74, 0x04108409),
                (0x78, 0x00000004),
                (0x7c, 0x00002000),
                (0x80, 0x00001000),
                (0x84, 0x0002a811),
                (0x88, 0x00000001),
                (0x8c, 0x00000801),
                (0xa8, 0x00030001),
                (0xac, 0x00000008),
            ],
            &[(0x14, 0xfffff000), (0x20, 0xffffc000)],
        ),
    ];
    let bars = REG_BAR0..REG_BAR0 + 4 * NUM_BARS as u16;
    let nonzero = |ecam: &PcieEcam, bdf, registers: std::ops::Range<u16>| {
        registers
            .step_by(4)
            .map(|reg| (reg, ecam.cfg_read(bdf_ecam_offset(bdf, reg), 4) as u32))
            .filter(|(_, value)| *value != 0)
            .collect::<Vec<_>>()
    };
    let mut ecam = with_hostmem_mib_env("1024", every_device);
    for (bdf, reset, sized) in EXPECTED {
        assert_eq!(nonzero(&ecam, *bdf, 0..0x100), *reset, "{bdf:?}");
        for reg in bars.clone().step_by(4) {
            ecam.cfg_write(bdf_ecam_offset(*bdf, reg), 4, 0xffff_ffff);
        }
        assert_eq!(nonzero(&ecam, *bdf, bars.clone()), *sized, "{bdf:?}");
    }
}

#[test]
fn only_the_memory_io_and_bus_master_command_bits_are_writable() {
    let mut ecam = PcieEcam::new();
    let command = ecam_offset(0, 0, 0, REG_COMMAND_STATUS);
    ecam.cfg_write(command, 4, 0xffff_ffff);
    assert_eq!(ecam.cfg_read(command, 4), u64::from(CMD_WRITABLE_MASK));
}

#[test]
fn the_gpu_device_id_can_be_overridden() {
    let ecam = PcieEcam::new_with_config(PcieEcamConfig {
        virtio_gpu_present: true,
        virtio_gpu_pci_device_id: 0x10f7,
        ..PcieEcamConfig::default()
    });
    let id = ecam.cfg_read(bdf_ecam_offset(VIRTIO_GPU_BDF, REG_VENDOR_DEVICE), 4);
    assert_eq!(id, 0x10f7_1af4);
}

/// Windows writes D3hot at shutdown and polls for it; unsupported D1/D2 and
/// D3 -> D2 moves are ignored, and the rest of PMCSR (No_Soft_Reset) stays.
#[test]
fn nvme_power_state_follows_guest_writes() {
    let mut ecam = PcieEcam::new();
    let pmcsr = bdf_ecam_offset(NVME_BDF, u16::from(NVME_PM_CAP_OFFSET) + 4);
    for (written, read) in [(1, 0x08), (3, 0x0b), (2, 0x0b), (0, 0x08)] {
        ecam.cfg_write(pmcsr, 2, written);
        assert_eq!(ecam.cfg_read(pmcsr, 2), read, "after {written}");
    }
}

/// Linux leaves a sleeping device alone only when it says No_Soft_Reset. A VM
/// saved before the display said so resumes as its guest knew it.
#[test]
fn virtio_gpu_keeps_its_state_over_a_guest_sleep() {
    let mut ecam = every_device();
    let gpu = |ecam: &PcieEcam| ecam.function_at(VIRTIO_GPU_BDF).unwrap().clone();
    let pmcsr = gpu(&ecam).capability_offset(CAP_ID_PM).unwrap() + 4;
    let at = bdf_ecam_offset(VIRTIO_GPU_BDF, pmcsr);
    ecam.cfg_write(at, 2, 3);
    assert_eq!(ecam.cfg_read(at, 2), 0x0b);

    let mut old = every_device();
    let function = old.function_at_mut(VIRTIO_GPU_BDF).unwrap();
    function.cap_bytes.retain(|(offset, _)| *offset < pmcsr - 4);
    function.set_capability_byte(u16::from(VIRTIO_GPU_MSIX_CAP_OFFSET) + 1, 0);
    ecam.restore_state(&old.snapshot_state());
    assert_eq!(gpu(&ecam).capability_offset(CAP_ID_PM), None);
    assert!(gpu(&ecam).msix_capability_offset().is_some());
}

#[test]
fn hda_msi_takes_the_guests_address_data_and_enable() {
    let mut ecam = every_device();
    let msi = |reg| bdf_ecam_offset(HDA_BDF, u16::from(HDA_MSI_CAP_OFFSET) + reg);
    ecam.cfg_write(msi(4), 4, 0x8088_4003);
    ecam.cfg_write(msi(8), 4, 0x1234_5678);
    ecam.cfg_write(msi(12), 2, 0x61);
    ecam.cfg_write(msi(2), 2, 0xffff);
    assert_eq!(ecam.cfg_read(msi(2), 2), 0x0081, "only Enable is writable");
    assert_eq!(
        ecam.hda_msi_config(),
        HdaMsiConfig {
            enabled: true,
            address: 0x1234_5678_8088_4000,
            data: 0x61,
        }
    );
}
