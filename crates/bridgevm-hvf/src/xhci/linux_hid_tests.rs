//! The HID device as Linux's xhci-hcd and usbhid drive it. `Linux` follows drivers/usb/host/xhci*.c
//! (v6.18) where that driver is strict: its interrupt handler ignores an interrupt without
//! USBSTS.EINT, 64-bit registers are written as two dwords, a control transfer fails on a Success
//! event for any TRB but the Status Stage, a transfer needs a running endpoint context, and one
//! input transfer at a time is queued, after the handler for the last one has finished.

use super::test_support::{setup_packet_parameter, SetupPacketFields, TestRam, TRB_SIZE};
use super::*;
use crate::fwcfg::GuestMemoryMut;

const EVENT_RING_TABLE: u64 = 0x1000;
const EVENT_RING: u64 = 0x2000;
const COMMAND_RING: u64 = 0x3000;
const DCBAA: u64 = 0x4000;
const INPUT_CONTEXT: u64 = 0x5000;
const OUTPUT_CONTEXT: u64 = 0x5800;
const EP0_RING: u64 = 0x6000;
const HID_RINGS: [u64; 2] = [0x7000, 0x8000];
const CONTROL_BUFFER: u64 = 0x9000;
const HID_BUFFERS: [u64; 2] = [0x9800, 0x9900];
const RING_TRBS: u64 = 256;

const HID_ENDPOINTS: [u32; 2] = [3, 5];
const HID_REPORT_BYTES: [u32; 2] = [8, 6];

const USBCMD: u64 = 0x40;
const USBSTS: u64 = 0x44;
const PORTSC1: u64 = 0x440;
const DOORBELLS: u64 = 0x2000;
const EINT: u32 = 1 << 3;
const EHB: u64 = 1 << 3;

const CYCLE: u32 = 1;
const TOGGLE_CYCLE: u32 = 1 << 1;
const ISP: u32 = 1 << 2;
const IOC: u32 = 1 << 5;
const IDT: u32 = 1 << 6;
const DIR_IN: u32 = 1 << 16;
const SUCCESS: u32 = 1;
const SHORT_PACKET: u32 = 13;

const fn trb(kind: u32) -> u32 {
    kind << 10
}

struct Ring {
    base: u64,
    enqueue: u64,
    cycle: u32,
}

impl Ring {
    fn new(mem: &mut TestRam, base: u64) -> Self {
        let link = base + (RING_TRBS - 1) * TRB_SIZE;
        mem.write_u64(link, base);
        mem.write_u32(link + 12, trb(6) | TOGGLE_CYCLE);
        Self {
            base,
            enqueue: 0,
            cycle: CYCLE,
        }
    }

    fn pointer(&self) -> u64 {
        (self.base + self.enqueue * TRB_SIZE) | u64::from(self.cycle)
    }

    fn push(&mut self, mem: &mut TestRam, parameter: u64, status: u32, control: u32) -> u64 {
        if self.enqueue == RING_TRBS - 1 {
            let link = self.base + self.enqueue * TRB_SIZE;
            mem.write_u32(link + 12, trb(6) | TOGGLE_CYCLE | self.cycle);
            self.cycle ^= CYCLE;
            self.enqueue = 0;
        }
        let gpa = self.base + self.enqueue * TRB_SIZE;
        mem.write_u64(gpa, parameter);
        mem.write_u32(gpa + 8, status);
        mem.write_u32(gpa + 12, control | self.cycle);
        self.enqueue += 1;
        gpa
    }
}

#[derive(Default)]
struct ControlTransfer {
    data: u64,
    status: u64,
    requested: u32,
    actual: Option<u32>,
    done: bool,
}

struct Linux {
    xhci: XhciController,
    mem: TestRam,
    interrupt: bool,
    event: u64,
    event_cycle: u32,
    commands: Ring,
    command_done: Option<(u64, u32, u32)>,
    port_changes: u32,
    ep0: Ring,
    control: ControlTransfer,
    hid: [Ring; 2],
    /// The one queued input transfer of each endpoint.
    hid_queued: [Option<u64>; 2],
    reports: [Vec<Vec<u8>>; 2],
    /// Stop Endpoint commands are queued: transfers may come back Stopped.
    stopping: bool,
}

impl Linux {
    fn new() -> Self {
        let mut mem = TestRam::new(0xa000);
        Self {
            xhci: XhciController::new(),
            interrupt: false,
            event: 0,
            event_cycle: CYCLE,
            commands: Ring::new(&mut mem, COMMAND_RING),
            command_done: None,
            port_changes: 0,
            ep0: Ring::new(&mut mem, EP0_RING),
            control: ControlTransfer::default(),
            hid: HID_RINGS.map(|base| Ring::new(&mut mem, base)),
            hid_queued: [None; 2],
            reports: [Vec::new(), Vec::new()],
            stopping: false,
            mem,
        }
    }

    fn read(&self, offset: u64) -> u32 {
        self.xhci.mmio_read(offset, 4) as u32
    }

    /// writel, with the pointer drain and message flush VirtPlatform does after it.
    fn write(&mut self, offset: u64, value: u32) {
        self.xhci
            .mmio_write_with_mem(offset, 4, u64::from(value), &mut self.mem);
        while self.xhci.process_queued_dci5_pointer_input(&mut self.mem) {}
        self.deliver_messages();
    }

    /// lo_hi_writeq.
    fn write64(&mut self, offset: u64, value: u64) {
        self.write(offset, value as u32);
        self.write(offset + 4, (value >> 32) as u32);
    }

    fn deliver_messages(&mut self) {
        self.interrupt |= !self.xhci.sent_messages().is_empty();
    }

    /// xhci_irq, then usbhid queueing the next input transfer.
    fn run_interrupts(&mut self) {
        while std::mem::take(&mut self.interrupt) {
            if self.read(USBSTS) & EINT == 0 {
                continue; // IRQ_NONE
            }
            self.write(USBSTS, EINT);
            loop {
                let gpa = EVENT_RING + self.event * TRB_SIZE;
                let control = self.mem.read_u32(gpa + 12);
                if control & CYCLE != self.event_cycle {
                    break;
                }
                let parameter = self.mem.read_u64(gpa);
                let status = self.mem.read_u32(gpa + 8);
                self.handle_event(parameter, status, control);
                self.event += 1;
                if self.event == RING_TRBS {
                    self.event = 0;
                    self.event_cycle ^= CYCLE;
                }
            }
            self.write64(0x1038, (EVENT_RING + self.event * TRB_SIZE) | EHB);
            for index in 0..2 {
                if self.hid_queued[index].is_none() && !self.reports[index].is_empty() {
                    self.queue_hid(index);
                }
            }
        }
    }

    fn handle_event(&mut self, parameter: u64, status: u32, control: u32) {
        let code = status >> 24;
        let residual = status & 0xff_ffff;
        match ((control >> 10) & 0x3f, (control >> 16) & 0x1f) {
            (33, _) => self.command_done = Some((parameter, code, control >> 24)),
            (34, _) => {
                assert_eq!(code, SUCCESS, "xHC returned failed port status event");
                self.port_changes += 1;
            }
            (32, 1) => {
                let transfer = &mut self.control;
                if parameter == transfer.data && code == SHORT_PACKET {
                    transfer.actual = Some(transfer.requested - residual);
                } else {
                    assert_eq!(
                        (parameter, code),
                        (transfer.status, SUCCESS),
                        "Success on a control TRB without IOC set"
                    );
                    transfer.done = true;
                }
            }
            (32, 3 | 5) if self.stopping => assert_eq!(code, 26, "not Stopped"),
            (32, endpoint) => {
                let index = usize::from(endpoint == HID_ENDPOINTS[1]);
                assert_eq!(
                    self.hid_queued[index].take(),
                    Some(parameter),
                    "event for endpoint {endpoint} is not part of the current TD"
                );
                let length = (HID_REPORT_BYTES[index] - residual) as usize;
                let report = self.mem.read_bytes(HID_BUFFERS[index], length).unwrap();
                self.reports[index].push(report);
            }
            other => panic!("unexpected event {other:?}"),
        }
    }

    fn command(&mut self, parameter: u64, control: u32) -> u32 {
        let gpa = self.commands.push(&mut self.mem, parameter, 0, control);
        self.write(DOORBELLS, 0);
        self.run_interrupts();
        let (command, code, slot) = self.command_done.take().expect("command timed out");
        assert_eq!((command, code), (gpa, SUCCESS));
        slot
    }

    /// xhci_queue_ctrl_tx and process_ctrl_td; returns the bytes of an IN transfer.
    fn control(&mut self, packet: SetupPacketFields, out: &[u8]) -> Vec<u8> {
        let ep0_state = self.mem.read_u32(OUTPUT_CONTEXT + 0x20) & 7;
        assert_ne!(ep0_state, 0, "urb submitted to disabled ep");
        let length = u32::from(packet.length);
        let input = packet.bm_request_type & 0x80 != 0;
        let parameter = setup_packet_parameter(packet);
        let mem = &mut self.mem;
        self.ep0.push(mem, parameter, 8, trb(2) | IDT);
        let mut data = 0;
        if length > 0 {
            data = if input {
                self.ep0
                    .push(mem, CONTROL_BUFFER, length, trb(3) | ISP | DIR_IN)
            } else {
                let mut immediate = [0; 8];
                immediate[..out.len()].copy_from_slice(out);
                let parameter = u64::from_le_bytes(immediate);
                self.ep0.push(mem, parameter, length, trb(3) | IDT)
            };
        }
        let status_direction = if length > 0 && input { 0 } else { DIR_IN };
        let status = self.ep0.push(mem, 0, 0, trb(4) | IOC | status_direction);
        self.control = ControlTransfer {
            data,
            status,
            requested: length,
            ..Default::default()
        };
        self.write(DOORBELLS + 4, 1);
        self.run_interrupts();
        assert!(self.control.done, "control transfer timed out");
        let actual = self.control.actual.unwrap_or(length) as usize;
        self.mem.read_bytes(CONTROL_BUFFER, actual).unwrap()
    }

    fn request(&mut self, kind: u8, request: u8, value: u16, index: u16, length: u16) -> Vec<u8> {
        let packet = SetupPacketFields {
            bm_request_type: kind,
            request,
            value,
            index,
            length,
        };
        self.control(packet, &[])
    }

    fn queue_hid(&mut self, index: usize) {
        let trb_gpa = self.hid[index].push(
            &mut self.mem,
            HID_BUFFERS[index],
            HID_REPORT_BYTES[index],
            trb(1) | ISP | IOC,
        );
        self.hid_queued[index] = Some(trb_gpa);
        self.write(DOORBELLS + 4, HID_ENDPOINTS[index]);
    }

    /// xhci_reset, xhci_init, xhci_run.
    fn start_controller(&mut self) {
        self.write(USBCMD, 0);
        self.write(USBCMD, USB_CMD_HCRST);
        let vector = u64::from(XHCI_MSIX_TABLE_OFFSET);
        self.write64(vector, 0x0808_0040);
        self.write64(vector + 8, 130);

        self.write(0x78, 64);
        self.write64(0x58, self.commands.pointer());
        self.write64(0x70, DCBAA);
        self.mem.write_u64(EVENT_RING_TABLE, EVENT_RING);
        self.mem.write_u32(EVENT_RING_TABLE + 8, RING_TRBS as u32);
        self.write(0x1028, 1);
        self.write64(0x1030, EVENT_RING_TABLE);
        self.write64(0x1038, EVENT_RING);

        self.write(USBCMD, 1 << 2);
        self.write(0x1020, 1 << 1);
        self.write(USBCMD, (1 << 2) | USB_CMD_RS);
        self.run_interrupts();
        assert_eq!(self.port_changes, 1, "the connected port was not announced");
    }

    fn reset_port(&mut self) {
        const POWER: u32 = 1 << 9;
        const RESET: u32 = 1 << 4;
        const CHANGES: u32 = (1 << 17) | (1 << 21);
        let announced = self.port_changes;
        self.write(PORTSC1, POWER | RESET);
        self.run_interrupts();
        assert_eq!(self.port_changes, announced + 1, "port reset event lost");
        self.write(PORTSC1, POWER | CHANGES);
        assert_eq!(self.read(PORTSC1) & 3, 3, "port not connected and enabled");
    }

    fn address_device(&mut self, block_set_address: bool) {
        self.mem.write_u32(INPUT_CONTEXT, 0);
        self.mem.write_u32(INPUT_CONTEXT + 4, 0b11);
        let ep0 = INPUT_CONTEXT + 0x40;
        self.mem.write_u32(ep0 + 4, (4 << 3) | (64 << 16));
        self.mem.write_u64(ep0 + 8, self.ep0.pointer());
        let control = trb(11) | (1 << 24) | (u32::from(block_set_address) << 9);
        self.command(INPUT_CONTEXT, control);
    }

    /// Hub enumeration, then usbhid's probe and open of both interfaces.
    fn enumerate(&mut self) {
        self.reset_port();
        assert_eq!(self.command(0, trb(9)), 1);
        self.mem.write_u64(DCBAA + 8, OUTPUT_CONTEXT);

        // The first descriptor read happens before the device has an address.
        self.address_device(true);
        assert_eq!(self.request(0x80, 6, 0x0100, 0, 64).len(), 18);
        self.reset_port();
        self.command(0, trb(17) | (1 << 24));
        self.address_device(false);

        assert_eq!(self.request(0x80, 6, 0x0100, 0, 18).len(), 18);
        assert_eq!(self.request(0x80, 6, 0x0200, 0, 9)[2], 59);
        assert_eq!(self.request(0x80, 6, 0x0200, 0, 59).len(), 59);

        self.mem.write_u32(INPUT_CONTEXT, 0);
        self.mem
            .write_u32(INPUT_CONTEXT + 4, 1 | (1 << 3) | (1 << 5));
        for (index, endpoint) in HID_ENDPOINTS.into_iter().enumerate() {
            let context = INPUT_CONTEXT + 0x20 + u64::from(endpoint) * 0x20;
            self.mem.write_u32(context + 4, (7 << 3) | (8 << 16));
            self.mem.write_u64(context + 8, self.hid[index].pointer());
        }
        self.command(INPUT_CONTEXT, trb(12) | (1 << 24));
        self.request(0x00, 9, 1, 0, 0);

        // xhci_endpoint_reset: stop, then drop and add with the output context's dequeue.
        for endpoint in HID_ENDPOINTS {
            self.command(0, trb(15) | (1 << 24) | (endpoint << 16));
            let offset = u64::from(endpoint) * 0x20;
            let context = self.mem.read_bytes(OUTPUT_CONTEXT + offset, 32).unwrap();
            self.mem.write_u32(INPUT_CONTEXT, 1 << endpoint);
            self.mem.write_u32(INPUT_CONTEXT + 4, 1 | (1 << endpoint));
            self.mem
                .write_bytes(INPUT_CONTEXT + 0x20 + offset, &context);
            self.command(INPUT_CONTEXT, trb(12) | (1 << 24));
        }

        for interface in 0..2 {
            self.request(0x21, 0x0a, 0, interface, 0);
            assert_eq!(
                self.request(0x81, 6, 0x2200, interface, 64).len(),
                [64, 63][usize::from(interface)]
            );
        }
        let leds = SetupPacketFields {
            bm_request_type: 0x21,
            request: 9,
            value: 0x0200,
            index: 0,
            length: 1,
        };
        self.control(leds, &[1]);
        for index in 0..2 {
            self.queue_hid(index);
        }
    }
}

#[test]
fn linux_enumerates_the_hid_device_and_reads_every_key_and_pointer_report() {
    let mut linux = Linux::new();
    linux.start_controller();
    linux.enumerate();

    // Enough reports to wrap both input rings and the event ring. Each key's release waits
    // while the guest handles its press, with no transfer queued.
    let mut keys = Vec::new();
    let mut moves = Vec::new();
    for step in 0..300u16 {
        let usage = 4 + (step % 26) as u8;
        let key = SetupInputAction::Key {
            name: "key",
            modifier: 0,
            usage,
        };
        linux.xhci.queue_setup_input_actions(&[key]).unwrap();
        while linux.xhci.process_queued_dci3_input(&mut linux.mem) {
            linux.deliver_messages();
            linux.run_interrupts();
        }
        keys.push(vec![0, 0, usage, 0, 0, 0, 0, 0]);
        keys.push(vec![0; 8]);

        let position = PointerPosition::new(step, 2 * step).unwrap();
        linux
            .xhci
            .queue_pointer_input_actions(&[PointerInputAction::Click(position)])
            .unwrap();
        while linux.xhci.process_queued_dci5_pointer_input(&mut linux.mem) {
            linux.deliver_messages();
            linux.run_interrupts();
        }
        let [x0, x1] = step.to_le_bytes();
        let [y0, y1] = (2 * step).to_le_bytes();
        moves.push(vec![1, x0, x1, y0, y1, 0]);
        moves.push(vec![0, x0, x1, y0, y1, 0]);
    }
    assert_eq!(linux.reports, [keys, moves]);
}

/// xhci_bus_suspend and xhci_suspend, then xhci_resume. The desktop's idle suspend does this.
#[test]
fn linux_suspends_and_gets_its_keyboard_back() {
    let mut linux = Linux::new();
    linux.start_controller();
    linux.enumerate();

    // xhci_stop_device queues a Stop Endpoint for each endpoint, rings once and waits for the last.
    let mut last = 0;
    for endpoint in [5, 3, 1] {
        let stop = trb(15) | (1 << 24) | (endpoint << 16);
        last = linux.commands.push(&mut linux.mem, 0, 0, stop);
    }
    linux.hid_queued = [None; 2]; // killed; a Stopped event for one is expected
    linux.stopping = true;
    linux.write(DOORBELLS, 0);
    linux.run_interrupts();
    assert_eq!(linux.command_done.take(), Some((last, SUCCESS, 1)));

    const SAVE_STATE: u32 = 1 << 8;
    const RESTORE_STATE: u32 = 1 << 9;
    const RESTORE_ERROR: u32 = 1 << 10;
    let command = linux.read(USBCMD) & !USB_CMD_RS;
    linux.write(USBCMD, command);
    linux.write(USBCMD, command | SAVE_STATE);
    assert_eq!(linux.read(USBCMD), command, "the bit starts an action");
    // Its event ring position is not restored, so Linux must start the controller afresh.
    linux.write64(0x1030, EVENT_RING_TABLE);
    linux.write(USBCMD, command | RESTORE_STATE);
    assert_eq!(linux.read(USBCMD), command);
    assert_eq!(linux.read(USBSTS) & RESTORE_ERROR, RESTORE_ERROR);
    linux.write(USBCMD, USB_CMD_HCRST);
    assert_eq!(linux.read(USBSTS) & RESTORE_ERROR, 0);

    let mut linux = Linux::new();
    linux.start_controller();
    linux.enumerate();
    // finish_port_resume drops a device that does not answer this.
    assert_eq!(linux.request(0x80, 0, 0, 0, 2), [0, 0]);
}
