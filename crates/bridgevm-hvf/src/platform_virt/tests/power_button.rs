//! The ACPI power button reaches the guest through the GED selector and SPI 9.

use super::super::*;
use super::helpers::{platform, read};
use crate::machine;

const GED_INTID: u32 = 41;

#[test]
fn power_button_press_raises_spi_9_until_the_guest_reads_the_selector() {
    let mut p = platform();
    let mut mem = FlatGuestRam::new(machine::RAM_BASE, 0);
    p.press_power_button();
    assert_eq!(p.take_pending_spi_levels(), [(GED_INTID, true)]);

    let read = MmioOp::Read { size: 4 };
    assert_eq!(
        p.on_mmio(machine::ACPI_GED.base, read, &mut mem),
        MmioOutcome::ReadValue(2)
    );
    assert_eq!(p.take_pending_spi_levels(), [(GED_INTID, false)]);
    assert_eq!(
        p.on_mmio(machine::ACPI_GED.base, read, &mut mem),
        MmioOutcome::ReadValue(0)
    );
    assert!(p.take_pending_spi_levels().is_empty());
}

#[test]
fn guest_reset_lowers_an_unread_power_button_line() {
    let mut p = platform();
    let mut mem = FlatGuestRam::new(machine::RAM_BASE, 0);
    p.press_power_button();
    p.reset().unwrap();
    assert_eq!(p.take_pending_spi_levels(), [(GED_INTID, false)]);
    assert_eq!(read(&mut p, &mut mem, machine::ACPI_GED.base, 4), 0);
}

/// gpio-pl061.c binding the pin, then a press while Linux sleeps.
#[test]
fn the_wake_button_interrupts_until_the_pl061_driver_acknowledges_it() {
    const GPIO_INTID: u32 = 39;
    let mut p = platform();
    let mut mem = FlatGuestRam::new(machine::RAM_BASE, 0);
    assert_eq!(
        p.on_mmio(machine::GPIO.base, MmioOp::Read { size: 1 }, &mut mem),
        MmioOutcome::KnownUnimplemented("gpio"),
        "a Windows VM has none"
    );
    p.add_wake_button(1, false);
    let id = |p: &mut VirtPlatform, mem: &mut FlatGuestRam, base| {
        (0..4).fold(0, |id, byte| {
            id | read(p, mem, machine::GPIO.base + base + 4 * byte, 4) << (8 * byte)
        })
    };
    assert_eq!(id(&mut p, &mut mem, 0xfe0), 0x0004_1061);
    assert_eq!(id(&mut p, &mut mem, 0xff0), 0xb105_f00d);

    let write = |p: &mut VirtPlatform, mem: &mut FlatGuestRam, offset, value| {
        let op = MmioOp::Write { size: 1, value };
        assert_eq!(
            p.on_mmio(machine::GPIO.base + offset, op, mem),
            MmioOutcome::WriteAck
        );
    };
    write(&mut p, &mut mem, 0x40c, 1); // rising edge
    write(&mut p, &mut mem, 0x410, 1); // unmask
    assert_eq!(read(&mut p, &mut mem, machine::GPIO.base + 0x40c, 1), 1);
    p.press_wake_button();
    assert_eq!(p.take_pending_spi_levels(), [(GPIO_INTID, true)]);

    // The press survives a suspend of the VM.
    let saved = p.snapshot_state();
    let mut p = platform();
    p.add_wake_button(1, false);
    p.restore_state(&saved);
    assert_eq!(read(&mut p, &mut mem, machine::GPIO.base + 0x418, 1), 1);
    write(&mut p, &mut mem, 0x41c, 1); // acknowledge
    assert_eq!(p.take_pending_spi_levels(), [(GPIO_INTID, false)]);
    assert_eq!(read(&mut p, &mut mem, machine::GPIO.base + 0x418, 1), 0);
}

#[test]
fn a_linux_vm_suspended_before_it_had_a_wake_button_still_restores() {
    let saved = platform().snapshot_state();
    let mut p = platform();
    p.add_wake_button(1, false);
    p.restore_state(&saved);
    assert!(!p.guest_asleep());
}
