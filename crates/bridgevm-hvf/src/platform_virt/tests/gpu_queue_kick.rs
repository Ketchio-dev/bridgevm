//! A 3D device's control-queue kick, caught before the platform lock: the
//! queue wake knows the notify register's address exactly while the guest
//! decodes BAR4 there, and no other write counts as a kick.

use super::super::*;
use super::helpers::{pcie_cfg_gpa, platform_with_devices};
use crate::machine;
use crate::pcie;
use crate::virtio_gpu::{VirtioGpuQueueWake, VirtioPciGpu};
use crate::virtio_gpu_3d::MockBackend;
use std::sync::{Arc, Mutex};

const BAR: u64 = machine::PCIE_MMIO_32.base + 0x80_000;
const MOVED: u64 = machine::PCIE_MMIO_32.base + 0x100_000;
const NOTIFY: u64 = 0x3000;

fn cfg_write(platform: &mut VirtPlatform, mem: &mut FlatGuestRam, reg: u16, size: u8, value: u64) {
    let (_, device, function) = pcie::VIRTIO_GPU_BDF;
    let op = MmioOp::Write { size, value };
    let at = pcie_cfg_gpa(device, function, reg);
    assert_eq!(platform.on_mmio(at, op, mem), MmioOutcome::WriteAck);
}

fn program_bar4(platform: &mut VirtPlatform, mem: &mut FlatGuestRam, base: u64, decode: bool) {
    cfg_write(platform, mem, pcie::REG_BAR0 + 4 * 4, 4, base);
    cfg_write(platform, mem, pcie::REG_BAR0 + 5 * 4, 4, 0);
    let command = if decode { pcie::CMD_MEMORY_SPACE } else { 0 };
    cfg_write(
        platform,
        mem,
        pcie::REG_COMMAND_STATUS,
        2,
        u64::from(command),
    );
}

#[test]
fn only_the_decoded_control_kick_skips_the_platform_lock() {
    let mut platform = platform_with_devices(VirtPlatformDeviceConfig {
        virtio_gpu_present: true,
        ..VirtPlatformDeviceConfig::default()
    });
    let backend = Arc::new(Mutex::new(MockBackend::new_venus()));
    platform.virtio_gpu = Some(VirtioPciGpu::with_3d_backend(1280, 800, Box::new(backend)));
    let mut mem = FlatGuestRam::new(machine::RAM_BASE, 0x1000);
    // Programmed before the wake's install, as a restored checkpoint leaves it.
    program_bar4(&mut platform, &mut mem, BAR, true);
    let wake = Arc::new(VirtioGpuQueueWake::default());
    assert!(platform.set_virtio_gpu_queue_wake(Arc::clone(&wake)));

    assert!(!wake.kick_without_lock(BAR + NOTIFY, 1), "a cursor kick");
    assert!(
        !wake.kick_without_lock(BAR + NOTIFY + 4, 0),
        "another register"
    );
    assert!(!wake.take());
    assert!(wake.kick_without_lock(BAR + NOTIFY, 0), "the control kick");
    assert!(wake.take(), "the kick did not wake the queue thread");

    program_bar4(&mut platform, &mut mem, MOVED, true);
    assert!(
        !wake.kick_without_lock(BAR + NOTIFY, 0),
        "the BAR's old address"
    );
    assert!(
        wake.kick_without_lock(MOVED + NOTIFY, 0),
        "the BAR's new address"
    );

    program_bar4(&mut platform, &mut mem, MOVED, false);
    assert!(
        !wake.kick_without_lock(MOVED + NOTIFY, 0),
        "memory decode off"
    );

    program_bar4(&mut platform, &mut mem, BAR, true);
    platform.reset().unwrap();
    assert!(!wake.kick_without_lock(BAR + NOTIFY, 0), "after a reset");
}
