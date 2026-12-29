//! Checkpoint save and restore of the xHCI controller.
//!
//! Slot and endpoint contexts, rings and buffers live in guest RAM; the controller saves only its
//! registers and its positions in them.
//!
//! Host input is not resumed. Reports the guest had not read are dropped: after a live snapshot the
//! VM ran on and read them itself, and a suspend has waited for a guest that was reading. The
//! process that would send the `up` of a held key or button is gone too, so a restore releases every
//! key and button. The releases go through the normal queue functions, which keeps the
//! queued/emitted counters that VirtPlatform drains by in step with the queues.

use super::{
    event::{Interrupter, XHCI_INTERRUPTER_COUNT},
    hid_endpoint::HidEndpoint,
    ports::PortState,
    PointerInputAction, PointerPosition, SetupInputAction, XhciController,
};
use crate::checkpoint::{StateReader, StateWriter};

type KeyboardReport = [u8; 8];
type PointerReport = [u8; 6];

const NO_KEY: SetupInputAction = SetupInputAction::Key {
    name: "none",
    modifier: 0,
    usage: 0,
};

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
            gamepad,
            camera,
            slot1_ep0_dequeue,
            slot1_ep0_dcs,
            boot_keyboard_report_queue,
            hold_keyboard_reports: _, // set only during a guest access
            setup_input_report_stats: _,
            pointer_input_report_queue,
            pointer_input_report_stats: _,
            usb_configuration,
        } = self;

        let mut out = StateWriter::new();
        // Keep the two-interface layout byte for byte when the gamepad is off.
        out.write_u32(2 + u32::from(gamepad.is_some()) + 2 * u32::from(camera.is_some()));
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
        let [keyboard, pointer] = hid_endpoints;
        out.write_u64(keyboard.dequeue);
        // Older versions kept each ring's base, and more of the keyboard's, to
        // go back to completed transfers; restore skips them.
        out.write_u64(0);
        out.write_bool(keyboard.dcs);
        out.write_bool(false);
        out.write_u64(0);
        out.write_bool(false);
        out.write_u64(0);
        out.write_bool(false);
        out.write_bool(false);
        out.write_u64(pointer.dequeue);
        out.write_u64(0);
        out.write_bool(pointer.dcs);
        // Older versions kept the HID protocol the guest selected; nothing used it.
        for _ in 0..3 {
            out.write_u8(1);
        }
        out.write_u8(*usb_configuration);

        // An unread report may be the release of a key the guest saw go down.
        let reports: Vec<_> = boot_keyboard_report_queue.unread().collect();
        write_reports(&mut out, &reports);
        out.write_blob(&boot_keyboard_report_queue.held_report(None));
        // Older versions kept the unread pointer reports here.
        write_reports::<6>(&mut out, &[]);
        out.write_blob(&pointer_input_report_queue.idle_report());
        out.write_bool(*event_interrupt); // since version 2
        if let Some(pad) = gamepad {
            write_hid_endpoint(&mut out, &pad.endpoint);
            out.write_u64(pad.endpoint.dequeue);
            out.write_bool(pad.endpoint.dcs);
        }
        if let Some(camera) = camera {
            write_hid_endpoint(&mut out, &camera.endpoint);
            out.write_u64(camera.endpoint.dequeue);
            out.write_bool(camera.endpoint.dcs);
            out.write_bool(camera.committed);
            out.write_bool(camera.frame_id);
        }
        out.into_inner()
    }

    /// Needs a controller built like the saved one. The releases reach the guest at the next input
    /// drain, not here.
    pub fn restore_state(&mut self, data: &[u8]) {
        let mut input = StateReader::new(data);
        let version = input.read_u32();
        assert!(
            matches!(version, 1..=5),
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
            gamepad: None,
            camera: None,
            slot1_ep0_dequeue: input.read_u64(),
            slot1_ep0_dcs: input.read_bool(),
            boot_keyboard_report_queue: Default::default(),
            hold_keyboard_reports: false,
            setup_input_report_stats: Default::default(),
            pointer_input_report_queue: Default::default(),
            pointer_input_report_stats: Default::default(),
            usb_configuration: 0, // read below
        };

        // What `snapshot_state` writes between the control ring and the reports.
        self.hid_endpoints[0].dequeue = input.read_u64();
        input.read_u64();
        self.hid_endpoints[0].dcs = input.read_bool();
        input.read_bool();
        input.read_u64();
        input.read_bool();
        input.read_u64();
        input.read_bool();
        input.read_bool();
        self.hid_endpoints[1].dequeue = input.read_u64();
        input.read_u64();
        self.hid_endpoints[1].dcs = input.read_bool();
        for _ in 0..3 {
            input.read_u8();
        }
        self.usb_configuration = input.read_u8();

        let reports: Vec<KeyboardReport> = read_reports(&mut input);
        let held: KeyboardReport = read_report(&mut input);
        if !reports.is_empty() || held != [0; 8] {
            self.queue_setup_input_actions(&[NO_KEY])
                .expect("the keyboard queue is empty");
            // The press half of this tap says nothing new.
            self.boot_keyboard_report_queue.pop_front();
            self.setup_input_report_stats.queued_reports -= 1;
        }
        let _: Vec<PointerReport> = read_reports(&mut input);
        // The last report the guest read.
        let [buttons, x_low, x_high, y_low, y_high, _]: PointerReport = read_report(&mut input);
        if buttons != 0 {
            let x = u16::from_le_bytes([x_low, x_high]);
            let y = u16::from_le_bytes([y_low, y_high]);
            let position =
                PointerPosition::new(x, y).expect("invalid pointer position in xHCI snapshot");
            self.queue_pointer_input_actions(&[PointerInputAction::Release(position)])
                .expect("the pointer queue is empty");
        }
        // Version 1 does not say. A message sent just before it may not have reached the guest's
        // handler, which needs EINT; the bit set without one is harmless.
        self.event_interrupt = version == 1 || input.read_bool();
        if matches!(version, 3 | 5) {
            let mut endpoint = read_hid_endpoint(&mut input);
            endpoint.dequeue = input.read_u64();
            endpoint.dcs = input.read_bool();
            // Keep the guest's ring but release every button and centre both sticks.
            self.gamepad = Some(super::gamepad::Gamepad {
                endpoint,
                ..Default::default()
            });
        }
        if version >= 4 {
            self.enable_camera();
            let camera = self.camera.as_mut().unwrap();
            camera.endpoint = read_hid_endpoint(&mut input);
            camera.endpoint.dequeue = input.read_u64();
            camera.endpoint.dcs = input.read_bool();
            camera.committed = input.read_bool();
            camera.frame_id = input.read_bool();
        }
        input.finish();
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
    let HidEndpoint { state, pending, .. } = *endpoint; // its ring is written after EP0's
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
        ..Default::default()
    }
}
