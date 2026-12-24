//! A controller with its rings set up, driven the way a guest driver drives it.

use super::test_support::{
    setup_event_ring, setup_secondary_event_ring, TestRam, CMD_RING, DOORBELL_BASE, EVENT_RING,
    EVENT_RING1, TRB_SIZE,
};
use super::XhciController;
use crate::fwcfg::GuestMemoryMut;

pub(super) const INPUT_CONTEXT: u64 = 0x5000;
pub(super) const EP0_RING: u64 = 0x6000;
pub(super) const DATA: u64 = 0x7000;
pub(super) const OUTPUT_CONTEXT: u64 = 0x8000;
pub(super) const SLOT1_DCBAA_ENTRY: u64 = 0x4008;

pub(super) const LINK: u32 = 6 << 10;
pub(super) const ADDRESS_DEVICE: u32 = (1 << 24) | (11 << 10);
pub(super) const SETUP: u32 = 2 << 10;
pub(super) const DATA_IN: u32 = (3 << 10) | (1 << 16);
pub(super) const DATA_OUT: u32 = 3 << 10;
pub(super) const STATUS: u32 = 4 << 10;
pub(super) const EVENT_DATA: u32 = 7 << 10;
pub(super) const IOC: u32 = 1 << 5;
pub(super) const CHAIN: u32 = 1 << 4;
pub(super) const IMMEDIATE: u32 = 1 << 6;
/// TRB status: post to interrupter 1.
pub(super) const INTERRUPTER_1: u32 = 1 << 22;

/// (parameter, status, control without the cycle bit)
pub(super) type RawTrb = (u64, u32, u32);

/// (parameter, completion code, length, control without the cycle bit)
pub(super) type Event = (u64, u32, u32, u32);

pub(super) const fn command_event(slot: u32) -> u32 {
    (slot << 24) | (33 << 10)
}
pub(super) const EP0_EVENT: u32 = (1 << 24) | (1 << 16) | (32 << 10);
pub(super) const EVENT_DATA_FLAG: u32 = 1 << 2;

pub(super) fn setup_packet(kind: u8, request: u8, value: u16, index: u16, length: u16) -> u64 {
    let [v0, v1] = value.to_le_bytes();
    let [i0, i1] = index.to_le_bytes();
    let [l0, l1] = length.to_le_bytes();
    u64::from_le_bytes([kind, request, v0, v1, i0, i1, l0, l1])
}

pub(super) struct Guest {
    pub(super) xhci: XhciController,
    pub(super) mem: TestRam,
    read_events: [u64; 2],
}

impl Guest {
    pub(super) fn new() -> Self {
        let mut xhci = XhciController::new();
        let mut mem = TestRam::new(0xa000);
        setup_event_ring(&mut xhci, &mut mem);
        setup_secondary_event_ring(&mut xhci, &mut mem);
        mem.write_u64(SLOT1_DCBAA_ENTRY, OUTPUT_CONTEXT);
        Self {
            xhci,
            mem,
            read_events: [0; 2],
        }
    }

    /// Slot 1 addressed with its control ring at `EP0_RING`.
    pub(super) fn addressed() -> Self {
        let mut guest = Self::new();
        guest.address_device();
        guest
    }

    pub(super) fn address_device(&mut self) {
        self.mem.write_u64(INPUT_CONTEXT + 0x48, EP0_RING | 1);
        self.command(INPUT_CONTEXT, ADDRESS_DEVICE);
    }

    pub(super) fn write_trbs(&mut self, mut gpa: u64, trbs: &[RawTrb]) {
        for (parameter, status, control) in trbs {
            self.mem.write_u64(gpa, *parameter);
            self.mem.write_u32(gpa + 8, *status);
            self.mem.write_u32(gpa + 12, control | 1);
            gpa += TRB_SIZE;
        }
    }

    pub(super) fn ring(&mut self, doorbell: u64, target: u64) -> bool {
        let offset = DOORBELL_BASE + doorbell * 4;
        self.xhci
            .mmio_write_with_mem(offset, 4, target, &mut self.mem)
    }

    /// Runs one command and returns its completion code; the event must name the command.
    pub(super) fn command(&mut self, parameter: u64, control: u32) -> u32 {
        let gpa = self.xhci.command_dequeue;
        self.write_trbs(gpa, &[(parameter, 0, control)]);
        assert!(self.ring(0, 0));
        assert_eq!(self.xhci.mmio_read(0x58, 8), (gpa + TRB_SIZE) | 1);
        let events = self.events(0);
        let slot = match (control >> 10) & 0x3f {
            23 => 0,
            _ => control >> 24,
        };
        let event = events.last().unwrap();
        assert_eq!((event.0, event.3), (gpa, command_event(slot)));
        event.1
    }

    /// Queues `trbs` at the control endpoint's dequeue pointer and rings its doorbell.
    pub(super) fn ep0(&mut self, trbs: &[RawTrb]) -> bool {
        self.write_trbs(self.xhci.slot1_ep0_dequeue, trbs);
        self.ring(1, 1)
    }

    /// The events posted to `interrupter` since the last call.
    pub(super) fn events(&mut self, interrupter: usize) -> Vec<Event> {
        let base = [EVENT_RING, EVENT_RING1][interrupter];
        let mut events = Vec::new();
        loop {
            let gpa = base + self.read_events[interrupter] * TRB_SIZE;
            let control = self.mem.read_u32(gpa + 12);
            if control & 1 == 0 {
                return events;
            }
            let status = self.mem.read_u32(gpa + 8);
            events.push((
                self.mem.read_u64(gpa),
                status >> 24,
                status & 0xff_ffff,
                control & !1,
            ));
            self.read_events[interrupter] += 1;
        }
    }

    pub(super) fn data(&self, length: usize) -> Vec<u8> {
        self.mem.read_bytes(DATA, length).unwrap()
    }

    pub(super) fn reset_controller(&mut self) {
        self.xhci.mmio_write(0x40, 4, 1 << 1);
        self.mem = TestRam::new(0xa000);
        self.read_events = [0; 2];
        setup_event_ring(&mut self.xhci, &mut self.mem);
        setup_secondary_event_ring(&mut self.xhci, &mut self.mem);
        self.mem.write_u64(SLOT1_DCBAA_ENTRY, OUTPUT_CONTEXT);
        assert_eq!(self.xhci.command_dequeue, CMD_RING);
    }
}
