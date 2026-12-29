use super::guest_test_support::*;
use super::test_support::{TestRam, EVENT_RING1, TRB_SIZE};
use super::usb_descriptors::*;
use super::*;
use crate::fwcfg::GuestMemoryMut;

const STATUS_TRB: RawTrb = (0, 0, STATUS);
/// Event Data parameters observed from Windows.
const COOKIE: u64 = 0xffff_b684_1bff_5790;
const STATUS_COOKIE: u64 = 0xffff_b684_1bff_57a0;

fn setup(kind: u8, request: u8, value: u16, index: u16, length: u16) -> RawTrb {
    (setup_packet(kind, request, value, index, length), 8, SETUP)
}

fn device_descriptor(length: u16) -> [RawTrb; 2] {
    let setup = setup(0x80, 6, 0x0100, 0, length);
    [setup, (DATA, u32::from(length), DATA_IN)]
}

#[test]
fn the_optional_gamepad_keeps_both_existing_hid_interfaces() {
    let mut guest = Guest::addressed();
    guest.xhci.enable_gamepad();
    let request = setup(0x80, 6, 0x0200, 0, 255);
    assert!(guest.ep0(&[request, (DATA, 255, DATA_IN), STATUS_TRB]));
    let config = guest.data(84);
    assert_eq!(&config[..5], &[9, 2, 84, 0, 3]);
    assert_eq!(&config[5..59], &CONFIGURATION_DESCRIPTOR[5..]);
    assert_eq!(&config[59..68], &[9, 4, 2, 0, 1, 3, 0, 0, 0]);
    assert_eq!(&config[77..84], &[7, 5, 0x83, 3, 16, 0, 4]);
    let request = setup(0x81, 6, 0x2200, 2, 255);
    assert!(guest.ep0(&[request, (DATA, 255, DATA_IN), STATUS_TRB]));
    let report = guest.data(usize::from(config[75]));
    assert_eq!(&report[..6], &[5, 1, 9, 5, 0xa1, 1]);
    assert_eq!(report.last(), Some(&0xc0));
    // A single range for X through Rz enumerates, but the WinMM reader crashed.
    for axis in 0x30..=0x35 {
        assert!(report.windows(4).any(|item| item == [9, axis, 0x81, 2]));
    }

    let sample = GamepadReport::new(2065, 2, [32767, 0, 0, 0, 0, 32767]).unwrap();
    guest.xhci.set_gamepad_report(sample);
    let request = setup(0xa1, 1, 0x0100, 2, 15);
    assert!(guest.ep0(&[request, (DATA, 15, DATA_IN), STATUS_TRB]));
    assert_eq!(guest.data(15), sample.0);
}

#[test]
fn descriptor_reads_return_at_most_what_was_asked_for() {
    for (kind, value, index, length, reply) in [
        (0x80, 0x0100, 0, 8, &DEVICE_DESCRIPTOR[..]),
        (0x80, 0x0100, 0, 18, &DEVICE_DESCRIPTOR),
        (0x80, 0x0100, 0, 64, &DEVICE_DESCRIPTOR),
        (0x80, 0x0200, 0, 9, &CONFIGURATION_DESCRIPTOR),
        (0x80, 0x0200, 0, 59, &CONFIGURATION_DESCRIPTOR),
        (0x80, 0x0200, 0, 255, &CONFIGURATION_DESCRIPTOR),
        (0x80, 0x0300, 0, 2, &STRING0_DESCRIPTOR),
        (0x81, 0x2100, 0, 9, &CONFIGURATION_DESCRIPTOR[18..27]),
        (0x81, 0x2100, 1, 9, &CONFIGURATION_DESCRIPTOR[43..52]),
        (0x81, 0x2200, 0, 64, &HID_REPORT_DESCRIPTOR),
        (0x81, 0x2200, 0, 255, &HID_REPORT_DESCRIPTOR),
        (0x81, 0x2200, 1, 63, &HID_POINTER_REPORT_DESCRIPTOR),
    ] {
        let mut guest = Guest::addressed();
        guest.mem.write_bytes(DATA, &[0xaa; 256]);
        let data = (DATA, u32::from(length), DATA_IN);
        assert!(guest.ep0(&[setup(kind, 6, value, index, length), data, STATUS_TRB]));

        let sent = reply.len().min(usize::from(length));
        assert_eq!(
            guest.data(sent),
            reply[..sent],
            "{value:#x}/{index}/{length}"
        );
        assert_eq!(guest.data(256)[sent..], [0xaa; 256][sent..]);
        let missing = u32::from(length) - sent as u32;
        let data_code = if missing > 0 { 13 } else { 1 };
        assert_eq!(
            guest.events(0),
            [
                (EP0_RING, 1, 0, EP0_EVENT),
                (EP0_RING + TRB_SIZE, data_code, missing, EP0_EVENT),
                (EP0_RING + 2 * TRB_SIZE, 1, 0, EP0_EVENT),
            ]
        );
        assert_eq!(guest.xhci.slot1_ep0_dequeue, EP0_RING + 3 * TRB_SIZE);
    }
}

#[test]
fn get_configuration_returns_the_selected_one() {
    let mut guest = Guest::addressed();
    let get = [setup(0x80, 8, 0, 0, 1), (DATA, 1, DATA_IN), STATUS_TRB];
    for value in [1, 0, 1] {
        assert!(guest.ep0(&[setup(0, 9, value, 0, 0), STATUS_TRB]));
        assert!(guest.ep0(&get));
        assert_eq!(guest.data(1), [value as u8]);
    }
    guest.reset_controller();
    guest.address_device();
    guest.mem.write_bytes(DATA, &[0xaa]);
    assert!(guest.ep0(&get));
    assert_eq!(guest.data(1), [0]);
}

#[test]
fn requests_without_data_complete() {
    for packet in [
        setup(0x00, 9, 1, 0, 0),
        // SET_PROTOCOL and SET_IDLE for both interfaces: a stall makes Windows re-enumerate.
        setup(0x21, 0x0b, 0, 0, 0),
        setup(0x21, 0x0b, 1, 0, 0),
        setup(0x21, 0x0b, 1, 1, 0),
        setup(0x21, 0x0a, 0, 0, 0),
        setup(0x21, 0x0a, 0, 1, 0),
        // CLEAR_FEATURE(ENDPOINT_HALT) on both interrupt endpoints.
        setup(0x02, 1, 0, 0x81, 0),
        setup(0x02, 1, 0, 0x82, 0),
    ] {
        let mut guest = Guest::addressed();
        assert!(guest.ep0(&[packet, STATUS_TRB]), "{packet:x?}");
        let status = EP0_RING + TRB_SIZE;
        let events = [(EP0_RING, 1, 0, EP0_EVENT), (status, 1, 0, EP0_EVENT)];
        assert_eq!(guest.events(0), events);
        assert_eq!(guest.xhci.slot1_ep0_dequeue, status + TRB_SIZE);
        assert_eq!(guest.xhci.hid_endpoints[1].dequeue, 0);
    }
}

#[test]
fn unsupported_and_malformed_transfers_have_no_effect() {
    let data_in = (DATA, 1, DATA_IN);
    let data_out = (DATA, 1, DATA_OUT);
    let [device, device_data] = device_descriptor(18);
    let transfers: [&[RawTrb]; 7] = [
        &[setup(0x00, 9, 1, 0, 0)],
        // Windows' first boot is faster without an answer to its 0xEE string request.
        &[setup(0x80, 6, 0x03ee, 0, 18), device_data, STATUS_TRB],
        &[setup(0x80, 8, 0, 0, 1), data_out, STATUS_TRB],
        &[setup(0x21, 9, 0x0200, 0, 1), data_in, STATUS_TRB],
        &[device, (DATA, 18, DATA_OUT), STATUS_TRB],
        // A TRB that is neither Event Data nor the Status Stage, and no setup at all.
        &[device, device_data, (0, 0, 9 << 10), STATUS_TRB],
        &[STATUS_TRB],
    ];
    for transfer in transfers {
        let mut guest = Guest::addressed();
        guest.mem.write_bytes(DATA, &[0xaa; 18]);
        assert!(!guest.ep0(transfer), "{transfer:x?}");
        assert_eq!(guest.data(18), [0xaa; 18]);
        assert_eq!(guest.events(0), []);
        assert_eq!(guest.xhci.slot1_ep0_dequeue, EP0_RING);
    }
}

/// `lsusb -v` asks for a device qualifier and a debug descriptor; each unanswered request held the
/// control endpoint until the guest's five-second timeout.
#[test]
fn a_request_the_device_lacks_stalls_and_the_endpoint_recovers() {
    const RESET_ENDPOINT: u32 = (1 << 24) | (1 << 16) | (14 << 10);
    const SET_TR_DEQUEUE: u32 = (1 << 24) | (1 << 16) | (16 << 10);
    let data = (DATA, 10, DATA_IN);
    for (transfer, residual) in [
        (vec![setup(0x80, 6, 0x0600, 0, 10), data, STATUS_TRB], 10),
        (vec![setup(0x21, 0x55, 0, 1, 0), STATUS_TRB], 0),
        (vec![setup(0x00, 9, 2, 0, 0), STATUS_TRB], 0),
        (vec![setup(0x02, 1, 0, 0x83, 0), STATUS_TRB], 0),
    ] {
        let mut guest = Guest::addressed();
        guest.mem.write_bytes(DATA, &[0xaa; 18]);
        assert!(guest.ep0(&transfer), "{transfer:x?}");
        let stalled = EP0_RING + TRB_SIZE;
        assert_eq!(guest.events(0), [(stalled, 6, residual, EP0_EVENT)]);
        let state = |guest: &Guest| guest.mem.read_u32(OUTPUT_CONTEXT + 0x20) & 7;
        assert_eq!(state(&guest), 2, "Halted");
        assert!(!guest.ring(1, 1), "a halted endpoint runs nothing");
        assert_eq!(guest.events(0), []);

        assert_eq!(guest.command(0, RESET_ENDPOINT), 1);
        assert_eq!(state(&guest), 3, "Stopped");
        let next = EP0_RING + transfer.len() as u64 * TRB_SIZE;
        assert_eq!(guest.command(next | 1, SET_TR_DEQUEUE), 1);
        assert_eq!(guest.data(18), [0xaa; 18]);
        let [device, device_data] = device_descriptor(18);
        assert!(guest.ep0(&[device, device_data, STATUS_TRB]));
        assert_eq!(guest.data(18), DEVICE_DESCRIPTOR);
        assert_eq!(guest.command(0, RESET_ENDPOINT), 19, "not halted");
    }
}

#[test]
fn only_slot_1s_control_doorbell_runs_the_control_ring() {
    let mut guest = Guest::addressed();
    let [setup, data] = device_descriptor(18);
    guest.write_trbs(EP0_RING, &[setup, data, STATUS_TRB]);
    assert!(!guest.ring(2, 1));
    assert!(!guest.ring(1, 2));
    guest.xhci.mmio_write(0x40, 4, u64::from(USB_CMD_HCRST));
    assert!(!guest.ring(1, 1), "the ring from before the reset ran");
    assert_eq!(guest.data(18), [0; 18]);
}

/// Windows ends the data stage, and in bootmgr the status stage too, with an Event Data TRB that
/// asks for the one completion event, on interrupter 1.
#[test]
fn event_data_replaces_the_events_of_its_stages() {
    for (length, code) in [(18, 1), (64, 13)] {
        for trailing in [false, true] {
            let mut guest = Guest::addressed();
            let [setup, data] = device_descriptor(length);
            let event_data = |cookie| (cookie, INTERRUPTER_1, EVENT_DATA | IOC);
            let mut transfer = vec![setup, data, event_data(COOKIE), STATUS_TRB];
            let ed = EP0_EVENT | EVENT_DATA_FLAG;
            let mut events = vec![(COOKIE, code, 18, ed)];
            if trailing {
                transfer[3].2 |= CHAIN;
                transfer.push(event_data(STATUS_COOKIE));
                events.push((STATUS_COOKIE, 1, 0, ed));
            }
            let end = EP0_RING + transfer.len() as u64 * TRB_SIZE;
            assert!(guest.ep0(&transfer));
            assert_eq!(guest.data(18), DEVICE_DESCRIPTOR);
            assert_eq!(guest.events(1), events);
            assert_eq!(guest.events(0), []);
            assert_eq!(guest.xhci.slot1_ep0_dequeue, end);
            assert_eq!(guest.mem.read_u64(OUTPUT_CONTEXT + 0x28), end | 1);
        }
    }
}

#[test]
fn the_led_report_completes_from_memory_and_as_immediate_data() {
    // Windows puts the byte in the TRB (IDT): the parameter is not an address. Left pending, the
    // request stalled shutdown by about two seconds.
    for (parameter, control) in [
        (DATA, DATA_OUT),
        (0x5a5a_0000_0000_0000, DATA_OUT | IMMEDIATE),
        (u64::MAX - 0xfd, DATA_OUT | IMMEDIATE),
    ] {
        let mut guest = Guest::addressed();
        let packet = setup(0x21, 9, 0x0200, 0, 1);
        assert!(guest.ep0(&[packet, (parameter, 1, control), STATUS_TRB]));
        assert_eq!(guest.events(0).len(), 3);
    }
}

#[test]
fn a_control_transfer_can_cross_its_rings_link_trb_anywhere() {
    const NEXT: u64 = 0x6800;
    let link = (NEXT, 0, LINK | (1 << 1));
    // The LED report as Windows sends it at shutdown, on every boot but a VM's first with the
    // Link TRB before the status stage: left pending, Windows reset the controller.
    let transfer = [
        setup(0x21, 9, 0x0200, 0, 1),
        (2, 1, DATA_OUT | IMMEDIATE | CHAIN),
        (COOKIE, 0, EVENT_DATA | IOC),
        (0, 0, STATUS | CHAIN),
        (STATUS_COOKIE, 0, EVENT_DATA | IOC),
    ];
    let ed = EP0_EVENT | EVENT_DATA_FLAG;
    for before_link in 0..=transfer.len() {
        let mut guest = Guest::addressed();
        let (first, second) = transfer.split_at(before_link);
        guest.write_trbs(NEXT, second);
        assert!(guest.ep0(&[first, &[link]].concat()), "{before_link}");
        assert_eq!(
            guest.events(0),
            [(COOKIE, 1, 1, ed), (STATUS_COOKIE, 1, 0, ed)]
        );
        let end = NEXT + second.len() as u64 * TRB_SIZE;
        assert_eq!(guest.xhci.slot1_ep0_dequeue, end);
    }

    let mut guest = Guest::addressed();
    assert!(!guest.ep0(&[(0xf000, 0, LINK)]), "the target is not memory");
}

#[test]
fn a_control_ring_at_the_end_of_the_address_space_is_ignored() {
    struct OneTrb([u8; 16]);
    const RING: u64 = u64::MAX - 15;
    impl GuestMemoryMut for OneTrb {
        fn write_bytes(&mut self, _: u64, _: &[u8]) -> bool {
            false
        }
        fn read_bytes(&self, gpa: u64, len: usize) -> Option<Vec<u8>> {
            (gpa == RING && len == 16).then(|| self.0.to_vec())
        }
    }
    let (parameter, status, control) = setup(0x80, 8, 0, 0, 1);
    let mut trb = [0; 16];
    trb[..8].copy_from_slice(&parameter.to_le_bytes());
    trb[8..12].copy_from_slice(&status.to_le_bytes());
    trb[12..].copy_from_slice(&(control | 1).to_le_bytes());
    let mut xhci = XhciController::new();
    xhci.slot1_ep0_dequeue = RING;
    assert!(!xhci.mmio_write_with_mem(0x2004, 4, 1, &mut OneTrb(trb)));
}

/// Records the control endpoint's state each time an event becomes visible on interrupter 1.
struct EventStates {
    ram: TestRam,
    states: Vec<u32>,
}

impl GuestMemoryMut for EventStates {
    fn read_bytes(&self, gpa: u64, len: usize) -> Option<Vec<u8>> {
        self.ram.read_bytes(gpa, len)
    }
    fn write_bytes(&mut self, gpa: u64, data: &[u8]) -> bool {
        if (EVENT_RING1..EVENT_RING1 + 0x100).contains(&gpa) && data.len() == 4 {
            let state = self.ram.read_u32(OUTPUT_CONTEXT + 0x20) & 7;
            self.states.push(state);
        }
        self.ram.write_bytes(gpa, data)
    }
}

#[test]
fn a_stopped_control_endpoint_runs_again_before_its_next_event() {
    const STOP: u32 = (1 << 24) | (1 << 16) | (15 << 10);
    const SET_TR_DEQUEUE: u32 = (1 << 24) | (1 << 16) | (16 << 10);
    let context = OUTPUT_CONTEXT + 0x20;
    let [setup, data] = device_descriptor(18);
    let cookie = (COOKIE, INTERRUPTER_1, EVENT_DATA | IOC);
    let mut guest = Guest::addressed();
    assert!(guest.ep0(&[setup, data, cookie, STATUS_TRB]));
    guest.command(0, STOP);
    assert_eq!(guest.mem.read_u32(context) & 7, 3);
    let end = EP0_RING + 4 * TRB_SIZE;
    assert_eq!(guest.mem.read_u64(context + 8), end | 1);

    guest.command(EP0_RING | 1, SET_TR_DEQUEUE);
    assert_eq!(guest.mem.read_u32(context) & 7, 3);
    assert_eq!(guest.mem.read_u64(context + 8), EP0_RING | 1);
    let mut mem = EventStates {
        ram: guest.mem,
        states: Vec::new(),
    };
    assert!(guest.xhci.mmio_write_with_mem(0x2004, 4, 1, &mut mem));
    assert_eq!(mem.states, [1]);
    assert_eq!(mem.ram.read_u64(context + 8), end | 1);

    // An empty ring leaves it Running too.
    guest.mem = mem.ram;
    guest.command(0, STOP);
    assert!(!guest.ring(1, 1));
    assert_eq!(guest.mem.read_u32(context) & 7, 1);
}
