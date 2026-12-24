use super::guest_test_support::Guest;
use super::ports::{PORT_REG_BASE, PORT_REG_STRIDE};
use super::*;

const CONNECTED: u32 = 1 << 0;
const ENABLED: u32 = 1 << 1;
const RESET: u32 = 1 << 4;
const RX_DETECT: u32 = 5 << 5;
const POLLING: u32 = 7 << 5;
const POWER: u32 = 1 << 9;
const HIGH_SPEED: u32 = 3 << 10;
const CONNECT_CHANGE: u32 = 1 << 17;
const RESET_CHANGE: u32 = 1 << 21;
const PORT_1_CHANGED: super::guest_test_support::Event = (1 << 24, 1, 0, 34 << 10);

fn portsc(guest: &Guest) -> u32 {
    guest.xhci.mmio_read(PORT_REG_BASE, 4) as u32
}

fn write_portsc(guest: &mut Guest, value: u32) {
    guest
        .xhci
        .mmio_write_with_mem(PORT_REG_BASE, 4, u64::from(value), &mut guest.mem);
}

#[test]
fn the_keyboard_and_pointer_are_on_port_1_and_the_others_are_empty() {
    let mut guest = Guest::new();
    let present = CONNECTED | ENABLED | POWER | HIGH_SPEED;
    assert_eq!(portsc(&guest), present | CONNECT_CHANGE);
    for port in 0..XHCI_PORT_COUNT as u64 {
        let portsc = PORT_REG_BASE + port * PORT_REG_STRIDE;
        guest.xhci.mmio_write(portsc, 4, 0);
        let expected = if port == 0 {
            present | CONNECT_CHANGE
        } else {
            POWER | RX_DETECT
        };
        let registers = [0, 4, 8, 12].map(|offset| guest.xhci.mmio_read(portsc + offset, 4));
        assert_eq!(registers, [u64::from(expected), 0, 0, 0]);
    }
    let past_the_last = PORT_REG_BASE + XHCI_PORT_COUNT as u64 * PORT_REG_STRIDE;
    assert_eq!(guest.xhci.mmio_read(past_the_last, 4), 0);
}

/// Whether or not the last driver saw the device, a controller reset announces it again, once the
/// next driver has an event ring.
#[test]
fn a_controller_reset_announces_the_device_and_the_port_reset_enables_it() {
    for seen_before in [false, true] {
        let mut guest = Guest::new();
        if seen_before {
            write_portsc(&mut guest, CONNECT_CHANGE);
            assert_eq!(portsc(&guest) & CONNECT_CHANGE, 0);
        }
        guest.reset_controller();
        let attached = CONNECTED | POWER | HIGH_SPEED;
        assert_eq!(portsc(&guest), attached | POLLING | CONNECT_CHANGE);

        // Programming the event ring posts the change, once.
        guest
            .xhci
            .mmio_write_with_mem(0x1030, 8, 0x2000, &mut guest.mem);
        guest.xhci.mmio_write_with_mem(0x40, 4, 1, &mut guest.mem);
        assert_eq!(guest.events(0), [PORT_1_CHANGED]);
        assert_eq!(guest.xhci.mmio_read(0x1020, 4), 3);

        write_portsc(&mut guest, CONNECT_CHANGE);
        assert_eq!(guest.events(0), []);
        write_portsc(&mut guest, RESET);
        assert_eq!(portsc(&guest), attached | ENABLED | RESET_CHANGE);
        assert_eq!(guest.events(0), [PORT_1_CHANGED]);
        write_portsc(&mut guest, RESET_CHANGE);
        assert_eq!(portsc(&guest), attached | ENABLED);
    }
}

#[test]
fn a_change_acknowledged_before_the_event_ring_exists_is_not_announced() {
    let mut guest = Guest::new();
    guest.reset_controller();
    write_portsc(&mut guest, CONNECT_CHANGE | RESET_CHANGE);
    guest
        .xhci
        .mmio_write_with_mem(0x1030, 8, 0x2000, &mut guest.mem);
    assert_eq!(guest.events(0), []);
    write_portsc(&mut guest, RESET);
    assert_eq!(guest.events(0), [PORT_1_CHANGED]);
}
