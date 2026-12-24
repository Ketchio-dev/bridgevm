use crate::msix::MsixTable;
use crate::pcie::XHCI_MSIX_VECTOR_COUNT;

use super::event::{Interrupter, XHCI_INTERRUPTER_COUNT};
use super::{
    pointer_input_report, ports::initial_ports, setup_input_report, XhciController,
    XhciHidSemanticStats, XhciPointerInputReportStats, XhciSetupInputReportStats,
};

impl Default for XhciController {
    fn default() -> Self {
        Self::new()
    }
}

impl XhciController {
    pub fn new() -> Self {
        Self {
            msix: MsixTable::new(XHCI_MSIX_VECTOR_COUNT),
            ports: initial_ports(),
            usb_command: 0,
            dnctrl: 0,
            crcr: 0,
            command_dequeue: 0,
            command_cycle: false,
            dcbaap: 0,
            config: 0,
            interrupters: [Interrupter::new(); XHCI_INTERRUPTER_COUNT],
            pending_interrupter_bits: 0,
            pending_enabled_interrupter_bits: 0,
            event_interrupt: false,
            port_status_change_pending: false,
            hid_endpoints: Default::default(),
            slot1_ep0_dequeue: 0,
            slot1_ep0_dcs: false,
            slot1_dci3_dequeue: 0,
            slot1_dci3_ring_base: 0,
            slot1_dci3_dcs: false,
            slot1_dci3_two_entry_queue_rearm: false,
            slot1_dci3_last_dequeue: 0,
            slot1_dci3_last_dcs: false,
            slot1_dci3_last_ring_base: 0,
            slot1_dci5_dequeue: 0,
            slot1_dci5_ring_base: 0,
            slot1_dci5_dcs: false,
            boot_keyboard_report_queue: setup_input_report::BootKeyboardReportQueue::default(),
            hold_keyboard_reports: false,
            setup_input_report_stats: XhciSetupInputReportStats::default(),
            pointer_input_report_queue: pointer_input_report::PointerInputReportQueue::default(),
            pointer_input_report_stats: XhciPointerInputReportStats::default(),
            event_lifecycle_stats: Default::default(),
            hid_semantic_stats: XhciHidSemanticStats::default(),
            usb_configuration: 0,
        }
    }

    /// Host-controller reset: everything a driver programmed. MSI-X and the ports are not part of it.
    pub(super) fn reset_programmed_state(&mut self) {
        self.dnctrl = 0;
        self.crcr = 0;
        self.command_dequeue = 0;
        self.command_cycle = false;
        self.dcbaap = 0;
        self.config = 0;
        self.port_status_change_pending = false;
        self.slot1_ep0_dequeue = 0;
        self.slot1_ep0_dcs = false;
        self.invalidate_slot1_dci3_endpoint_state();
        self.invalidate_slot1_dci5_endpoint_state();
        self.boot_keyboard_report_queue.clear();
        self.pointer_input_report_queue.clear();
        self.setup_input_report_stats.controller_reset_generation += 1;
        self.pointer_input_report_stats.controller_reset_generation += 1;
        self.usb_configuration = 0;
        self.interrupters = [Interrupter::new(); XHCI_INTERRUPTER_COUNT];
        self.pending_interrupter_bits = 0;
        self.pending_enabled_interrupter_bits = 0;
        self.event_interrupt = false;
    }
}
