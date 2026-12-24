//! Checkpoint save and restore of the xHCI controller.
//!
//! Slot and endpoint contexts, rings and buffers live in guest RAM; the controller saves only its
//! registers and its positions in them.
//!
//! Host input is not resumed as it was. Reports the guest has not read yet are still delivered, but
//! the process that would send the `up` of a held key or button is gone, so nothing stays held: the
//! restored queues always end with every key and button released. Reports are queued again through
//! the normal queue functions, which also keeps the queued/emitted counters that VirtPlatform
//! drains by in step with the queues.

use super::{
    event::{Interrupter, XHCI_INTERRUPTER_COUNT},
    hid_endpoint::HidEndpoint,
    ports::PortState,
    PointerInputAction, PointerPosition, SetupInputAction, XhciController, XhciHidSemanticStats,
};
use crate::checkpoint::{StateReader, StateWriter};

type KeyboardReport = [u8; 8];
type PointerReport = [u8; 6];

const NO_KEY: SetupInputAction = SetupInputAction::Key {
    name: "none",
    modifier: 0,
    usage: 0,
};
/// The most actions the pointer queue takes at once.
const MAX_POINTER_ACTIONS: usize = 16;

impl XhciController {
    pub fn snapshot_state(&self) -> Vec<u8> {
        // Every field is named, so a new one does not compile until it is saved or skipped here.
        let Self {
            msix,
            ports,
            usb_command,
            dnctrl,
            crcr,
            command_dequeue,
            command_cycle,
            dcbaap,
            config,
            interrupters,
            pending_interrupter_bits,
            pending_enabled_interrupter_bits,
            event_interrupt,
            port_status_change_pending,
            hid_endpoints,
            slot1_ep0_dequeue,
            slot1_ep0_dcs,
            slot1_dci3_dequeue,
            slot1_dci3_ring_base,
            slot1_dci3_dcs,
            slot1_dci3_two_entry_queue_rearm,
            slot1_dci3_last_dequeue,
            slot1_dci3_last_dcs,
            slot1_dci3_last_ring_base,
            slot1_dci3_last_ring_dcs,
            slot1_dci3_last_reusable,
            slot1_dci5_dequeue,
            slot1_dci5_ring_base,
            slot1_dci5_dcs,
            slot1_dci5_last_drain_blocked: _, // trace
            boot_keyboard_report_queue: _,    // queued_keyboard_reports
            hold_keyboard_reports: _,         // set only during a guest access
            setup_input_report_stats: _,
            pointer_input_report_queue,
            pointer_input_report_stats: _,
            event_lifecycle_stats: _,
            hid_semantic_stats,
            usb_configuration,
        } = self;

        let mut out = StateWriter::new();
        out.write_u32(2);
        out.write_blob(&msix.snapshot_state());
        for port in ports {
            port.snapshot(&mut out);
        }
        out.write_u32(*usb_command);
        out.write_u32(*dnctrl);
        out.write_u64(*crcr);
        out.write_u64(*command_dequeue);
        out.write_bool(*command_cycle);
        out.write_u64(*dcbaap);
        out.write_u32(*config);
        for interrupter in interrupters {
            write_interrupter(&mut out, interrupter);
        }
        out.write_u32(*pending_interrupter_bits);
        out.write_u32(*pending_enabled_interrupter_bits);
        out.write_bool(*port_status_change_pending);
        for endpoint in hid_endpoints {
            write_hid_endpoint(&mut out, endpoint);
        }
        out.write_u64(*slot1_ep0_dequeue);
        out.write_bool(*slot1_ep0_dcs);
        out.write_u64(*slot1_dci3_dequeue);
        out.write_u64(*slot1_dci3_ring_base);
        out.write_bool(*slot1_dci3_dcs);
        out.write_bool(*slot1_dci3_two_entry_queue_rearm);
        out.write_u64(*slot1_dci3_last_dequeue);
        out.write_bool(*slot1_dci3_last_dcs);
        out.write_u64(*slot1_dci3_last_ring_base);
        out.write_bool(*slot1_dci3_last_ring_dcs);
        out.write_bool(*slot1_dci3_last_reusable);
        out.write_u64(*slot1_dci5_dequeue);
        out.write_u64(*slot1_dci5_ring_base);
        out.write_bool(*slot1_dci5_dcs);
        // The HID protocol the guest selected is kept with the counters.
        out.write_u8(hid_semantic_stats.current_protocol);
        for protocol in hid_semantic_stats.current_protocol_by_interface {
            out.write_u8(protocol);
        }
        out.write_u8(*usb_configuration);

        let (reports, held) = self.queued_keyboard_reports();
        write_reports(&mut out, &reports);
        out.write_blob(&held);

        let mut pointer_queue = pointer_input_report_queue.clone();
        let mut reports = Vec::new();
        while let Some(report) = pointer_queue.peek() {
            reports.push(report.bytes());
            pointer_queue.pop_front();
        }
        write_reports(&mut out, &reports);
        out.write_blob(&pointer_input_report_queue.idle_report());
        out.write_bool(*event_interrupt); // since version 2
        out.into_inner()
    }

    /// Needs a controller built like the saved one. Queued input reaches the guest at the next
    /// input drain, not here.
    pub fn restore_state(&mut self, data: &[u8]) {
        let mut input = StateReader::new(data);
        let version = input.read_u32();
        assert!(
            matches!(version, 1 | 2),
            "unsupported xHCI snapshot version"
        );
        self.msix.restore_state(&input.read_blob());
        // Fields are read in the order they are written here, which is the snapshot's order.
        *self = Self {
            msix: self.msix.clone(),
            ports: std::array::from_fn(|_| PortState::restored(&mut input)),
            usb_command: input.read_u32(),
            dnctrl: input.read_u32(),
            crcr: input.read_u64(),
            command_dequeue: input.read_u64(),
            command_cycle: input.read_bool(),
            dcbaap: input.read_u64(),
            config: input.read_u32(),
            interrupters: std::array::from_fn::<_, XHCI_INTERRUPTER_COUNT, _>(|_| {
                read_interrupter(&mut input)
            }),
            pending_interrupter_bits: input.read_u32(),
            pending_enabled_interrupter_bits: input.read_u32(),
            event_interrupt: false, // read last
            port_status_change_pending: input.read_bool(),
            hid_endpoints: std::array::from_fn(|_| read_hid_endpoint(&mut input)),
            slot1_ep0_dequeue: input.read_u64(),
            slot1_ep0_dcs: input.read_bool(),
            slot1_dci3_dequeue: input.read_u64(),
            slot1_dci3_ring_base: input.read_u64(),
            slot1_dci3_dcs: input.read_bool(),
            slot1_dci3_two_entry_queue_rearm: input.read_bool(),
            slot1_dci3_last_dequeue: input.read_u64(),
            slot1_dci3_last_dcs: input.read_bool(),
            slot1_dci3_last_ring_base: input.read_u64(),
            slot1_dci3_last_ring_dcs: input.read_bool(),
            slot1_dci3_last_reusable: input.read_bool(),
            slot1_dci5_dequeue: input.read_u64(),
            slot1_dci5_ring_base: input.read_u64(),
            slot1_dci5_dcs: input.read_bool(),
            slot1_dci5_last_drain_blocked: None,
            boot_keyboard_report_queue: Default::default(),
            hold_keyboard_reports: false,
            setup_input_report_stats: Default::default(),
            pointer_input_report_queue: Default::default(),
            pointer_input_report_stats: Default::default(),
            event_lifecycle_stats: Default::default(),
            hid_semantic_stats: XhciHidSemanticStats {
                current_protocol: input.read_u8(),
                current_protocol_by_interface: std::array::from_fn(|_| input.read_u8()),
                ..Default::default()
            },
            usb_configuration: input.read_u8(),
        };

        let reports = read_reports(&mut input);
        let held = read_report(&mut input);
        self.requeue_keyboard_reports(&reports, held);
        let reports = read_reports(&mut input);
        let current = read_report(&mut input);
        self.requeue_pointer_reports(&reports, current);
        // Version 1 does not say. A message sent just before it may not have reached the guest's
        // handler, which needs EINT; the bit set without one is harmless.
        self.event_interrupt = version == 1 || input.read_bool();
        input.finish();
    }

    /// The keyboard reports the guest has not read, and the report of the keys held after them.
    fn queued_keyboard_reports(&self) -> (Vec<KeyboardReport>, KeyboardReport) {
        let mut probe = self.clone();
        let mut reports = Vec::new();
        while let Some(report) = probe.boot_keyboard_report_queue.peek() {
            reports.push(report.bytes());
            probe.boot_keyboard_report_queue.pop_front();
        }
        // A tap of no key reports exactly the held keys.
        probe
            .queue_setup_input_actions(&[NO_KEY])
            .expect("the keyboard queue is empty");
        let held = probe
            .boot_keyboard_report_queue
            .peek()
            .expect("a tap was queued")
            .bytes();
        (reports, held)
    }

    /// Queues each undelivered key report as a tap, so typed text still arrives and every key is
    /// released. A key the guest already sees as held goes up with the first of these reports.
    fn requeue_keyboard_reports(&mut self, reports: &[KeyboardReport], held: KeyboardReport) {
        // Taps are queued as (key, release) pairs and read from the front, so an odd count starts
        // with a report whose partner is gone: a tap's release, or one `down` or `up`.
        let (single, pairs) = reports.split_at(reports.len() % 2);
        let mut taps: Vec<_> = single.iter().map(|report| tap(report, &[0; 8])).collect();
        taps.extend(pairs.chunks_exact(2).map(|pair| tap(&pair[0], &pair[1])));
        let rearm = self.slot1_dci3_two_entry_queue_rearm;
        if !taps.is_empty() {
            self.queue_setup_input_actions(&taps)
                .expect("restored keys fit the empty queue");
            // Queueing arms the ring rearm; these reports had already been through that.
            self.slot1_dci3_two_entry_queue_rearm = rearm;
        } else if held != [0; 8] {
            self.queue_setup_input_actions(&[NO_KEY])
                .expect("a release fits the empty queue");
        }
        // An all-keys-up report (saved or synthesized) is a release, not a tap.
        // Drop the empty press half so it doesn't consume the next guest poll.
        let queue = &mut self.boot_keyboard_report_queue;
        if queue.peek().is_some_and(|report| report.bytes() == [0; 8]) {
            queue.pop_front();
            self.setup_input_report_stats.queued_reports -= 1;
        }
    }

    /// Queues the undelivered pointer reports again, then a release when a button would stay down.
    fn requeue_pointer_reports(&mut self, reports: &[PointerReport], current: PointerReport) {
        // What the guest saw last: queue it and mark it delivered.
        self.queue_pointer_input_actions(&[press(&current)])
            .expect("the pointer queue is empty");
        let delivered = self
            .pointer_input_report_queue
            .peek()
            .expect("a report was queued");
        self.record_pointer_input_report_emitted(delivered);
        self.pointer_input_report_queue.pop_front();

        let mut actions = Vec::new();
        let mut buttons = current[0];
        let mut rest = reports;
        while let [report, tail @ ..] = rest {
            rest = tail;
            if report[5] != 0 {
                actions.push(PointerInputAction::Scroll {
                    position: position(report),
                    delta: report[5] as i8,
                });
            } else {
                // A click is one action but two reports; keeping it whole keeps the sequence
                // within the action limit it was queued under.
                let release = [buttons, report[1], report[2], report[3], report[4], 0];
                if report[0] == buttons | 1 && tail.first() == Some(&release) {
                    actions.push(PointerInputAction::Click(position(report)));
                    rest = &tail[1..];
                    continue;
                }
                actions.push(press(report));
            }
            buttons = report[0];
        }
        if buttons != 0 {
            // Releasing matters more than the last action of a full queue.
            actions.truncate(MAX_POINTER_ACTIONS - 1);
            let last = reports.last().unwrap_or(&current);
            actions.push(PointerInputAction::Release(position(last)));
        }
        if !actions.is_empty() {
            self.queue_pointer_input_actions(&actions)
                .expect("restored pointer actions fit the empty queue");
        }
    }
}

/// The tap that `report` adds to the keys of `base`.
fn tap(report: &KeyboardReport, base: &KeyboardReport) -> SetupInputAction {
    let usage = report[2..]
        .iter()
        .rev()
        .find(|usage| !base[2..].contains(usage) && **usage != 0);
    SetupInputAction::Key {
        name: "restored",
        modifier: report[0],
        usage: usage.copied().unwrap_or(0),
    }
}

fn position(report: &PointerReport) -> PointerPosition {
    let x = u16::from_le_bytes([report[1], report[2]]);
    let y = u16::from_le_bytes([report[3], report[4]]);
    PointerPosition::new(x, y).expect("invalid pointer position in xHCI snapshot")
}

fn press(report: &PointerReport) -> PointerInputAction {
    PointerInputAction::Press {
        position: position(report),
        buttons: report[0],
    }
}

fn write_reports<const N: usize>(out: &mut StateWriter, reports: &[[u8; N]]) {
    out.write_u32(reports.len() as u32);
    for report in reports {
        out.write_blob(report);
    }
}

fn read_reports<const N: usize>(input: &mut StateReader) -> Vec<[u8; N]> {
    let count = input.read_u32();
    (0..count).map(|_| read_report(input)).collect()
}

fn read_report<const N: usize>(input: &mut StateReader) -> [u8; N] {
    let bytes = input.read_blob();
    bytes.try_into().expect("invalid HID report in snapshot")
}

fn write_interrupter(out: &mut StateWriter, interrupter: &Interrupter) {
    let Interrupter {
        iman,
        imod,
        erstsz,
        erstba,
        erdp,
        event_handler_busy,
        event_enqueue,
        event_cycle,
    } = *interrupter;
    out.write_u32(iman);
    out.write_u32(imod);
    out.write_u32(erstsz);
    out.write_u64(erstba);
    out.write_u64(erdp);
    out.write_bool(event_handler_busy);
    out.write_u32(event_enqueue);
    out.write_bool(event_cycle);
}

fn read_interrupter(input: &mut StateReader) -> Interrupter {
    Interrupter {
        iman: input.read_u32(),
        imod: input.read_u32(),
        erstsz: input.read_u32(),
        erstba: input.read_u64(),
        erdp: input.read_u64(),
        event_handler_busy: input.read_bool(),
        event_enqueue: input.read_u32(),
        event_cycle: input.read_bool(),
    }
}

fn write_hid_endpoint(out: &mut StateWriter, endpoint: &HidEndpoint) {
    let HidEndpoint { state, pending } = *endpoint;
    let (gpa, status) = pending.unwrap_or_default();
    out.write_u32(state);
    out.write_bool(pending.is_some());
    out.write_u64(gpa);
    out.write_u32(status);
}

fn read_hid_endpoint(input: &mut StateReader) -> HidEndpoint {
    let state = input.read_u32();
    let has_pending = input.read_bool();
    let pending = (input.read_u64(), input.read_u32());
    HidEndpoint {
        state,
        pending: has_pending.then_some(pending),
    }
}
