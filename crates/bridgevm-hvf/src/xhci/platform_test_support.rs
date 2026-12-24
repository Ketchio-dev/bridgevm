//! The controller behind its PCIe BAR, with both HID endpoints configured by the guest.

use crate::dtb::VirtFdtConfig;
use crate::fwcfg::GuestMemoryMut;
use crate::platform_virt::{FlatGuestRam, MmioOp, MmioOutcome, VirtPlatform};
use crate::{machine, pcie};

pub(super) const XHCI_BAR0: u64 = machine::PCIE_MMIO_32.base + 0x2_0000;
pub(super) const COMMAND_RING: u64 = machine::RAM_BASE + 0x1000;
const ERST: u64 = machine::RAM_BASE + 0x2000;
pub(super) const EVENT_RING: u64 = machine::RAM_BASE + 0x3000;
const DCBAA: u64 = machine::RAM_BASE + 0x4000;
const INPUT_CONTEXT: u64 = machine::RAM_BASE + 0x5000;
pub(super) const DCI3_RING: u64 = machine::RAM_BASE + 0x8000;
pub(super) const KEY_BUFFER: u64 = machine::RAM_BASE + 0x8800;
pub(super) const DCI5_RING: u64 = machine::RAM_BASE + 0xa000;
pub(super) const POINTER_BUFFER: u64 = machine::RAM_BASE + 0xb000;
pub(super) const TRB_SIZE: u64 = 16;
pub(super) const DCI3: u32 = 3;
pub(super) const DCI5: u32 = 5;
/// A Normal TRB of the first pass.
pub(super) const NORMAL: u32 = (1 << 10) | 1;

pub(super) fn configured_platform() -> (VirtPlatform, FlatGuestRam) {
    let mut platform = VirtPlatform::new(VirtFdtConfig::default());
    let mut mem = FlatGuestRam::new(machine::RAM_BASE, 0x10_000);
    write_pci_config(&mut platform, &mut mem, pcie::REG_BAR0, 4, XHCI_BAR0);
    let enable = u64::from(pcie::CMD_MEMORY_SPACE | pcie::CMD_BUS_MASTER);
    write_pci_config(&mut platform, &mut mem, pcie::REG_COMMAND_STATUS, 2, enable);

    write_trb(&mut mem, ERST, EVENT_RING, 16, 0);
    write_trb(&mut mem, DCBAA, 0, 0, 0);
    write_u64(&mut mem, DCBAA + 8, machine::RAM_BASE + 0x9000);
    write_u64(
        &mut mem,
        INPUT_CONTEXT,
        (1 << 32 << DCI3) | (1 << 32 << DCI5),
    );
    for (ep, ring) in [(DCI3, DCI3_RING), (DCI5, DCI5_RING)] {
        let context = INPUT_CONTEXT + 0x20 + u64::from(ep) * 0x20;
        write_u64(&mut mem, context + 8, ring | 1);
    }
    write_trb(&mut mem, COMMAND_RING, INPUT_CONTEXT, 0, command(12));
    for (offset, size, value) in [
        (0x58, 8, COMMAND_RING | 1),
        (0x70, 8, DCBAA),
        (0x78, 4, 1),
        (0x1020, 4, 2),
        (0x1028, 4, 1),
        (0x1030, 8, ERST),
        (0x1038, 8, EVENT_RING),
        (0x2000, 4, 0),
    ] {
        write_bar(&mut platform, &mut mem, offset, size, value);
    }
    assert_eq!(read_u32(&mem, EVENT_RING + 8), 1 << 24);
    (platform, mem)
}

/// A slot 1 command of the first pass.
pub(super) const fn command(trb_type: u32) -> u32 {
    (1 << 24) | (trb_type << 10) | 1
}

pub(super) fn write_pci_config(
    platform: &mut VirtPlatform,
    mem: &mut FlatGuestRam,
    register: u16,
    size: u8,
    value: u64,
) {
    let (_, device, function) = pcie::XHCI_BDF;
    let gpa = machine::PCIE_ECAM.base
        + (u64::from(device) << 15)
        + (u64::from(function) << 12)
        + u64::from(register);
    let outcome = platform.on_mmio(gpa, MmioOp::Write { size, value }, mem);
    assert_eq!(outcome, MmioOutcome::WriteAck);
}

pub(super) fn write_bar(
    platform: &mut VirtPlatform,
    mem: &mut FlatGuestRam,
    offset: u64,
    size: u8,
    value: u64,
) {
    let outcome = platform.on_mmio(XHCI_BAR0 + offset, MmioOp::Write { size, value }, mem);
    assert_eq!(outcome, MmioOutcome::WriteAck);
}

pub(super) fn ring_hid(platform: &mut VirtPlatform, mem: &mut FlatGuestRam, ep: u32) {
    write_bar(platform, mem, 0x2004, 4, u64::from(ep));
}

pub(super) fn write_trb(
    mem: &mut FlatGuestRam,
    gpa: u64,
    parameter: u64,
    status: u32,
    control: u32,
) {
    write_u64(mem, gpa, parameter);
    write_u64(mem, gpa + 8, u64::from(status) | (u64::from(control) << 32));
}

/// Posts transfer `index` of the keyboard ring, into its own buffer.
pub(super) fn post_key_transfer(mem: &mut FlatGuestRam, index: u64) {
    let trb = DCI3_RING + TRB_SIZE * index;
    write_trb(mem, trb, KEY_BUFFER + 0x20 * index, 8, NORMAL);
}

pub(super) fn key_report(mem: &FlatGuestRam, index: u64) -> Vec<u8> {
    mem.read_bytes(KEY_BUFFER + 0x20 * index, 8).unwrap()
}

pub(super) fn read_u32(mem: &FlatGuestRam, gpa: u64) -> u32 {
    u32::from_le_bytes(mem.read_bytes(gpa, 4).unwrap().try_into().unwrap())
}

pub(super) fn read_u64(mem: &FlatGuestRam, gpa: u64) -> u64 {
    u64::from_le_bytes(mem.read_bytes(gpa, 8).unwrap().try_into().unwrap())
}

fn write_u64(mem: &mut FlatGuestRam, gpa: u64, value: u64) {
    assert!(mem.write_bytes(gpa, &value.to_le_bytes()));
}
