use super::usb::SetupPacket;
use super::XhciController;

pub const XHCI_HID_INTERFACE_COUNT: usize = 2;
pub const XHCI_HID_PROTOCOL_BOOT: u8 = 0;
pub const XHCI_HID_PROTOCOL_REPORT: u8 = 1;
pub const XHCI_HID_BOOT_KEYBOARD_REPORT_BYTES: u8 = 8;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct XhciHidSemanticStats {
    pub total_setup_packets: u64,
    pub hid_report_descriptor_gets: u64,
    pub hid_report_descriptor_gets_by_interface: [u64; XHCI_HID_INTERFACE_COUNT],
    pub last_hid_report_descriptor_length: u16,
    pub last_hid_report_descriptor_length_by_interface: [u16; XHCI_HID_INTERFACE_COUNT],
    pub hid_class_descriptor_gets: u64,
    pub hid_class_descriptor_gets_by_interface: [u64; XHCI_HID_INTERFACE_COUNT],
    pub last_hid_class_descriptor_length: u16,
    pub last_hid_class_descriptor_length_by_interface: [u16; XHCI_HID_INTERFACE_COUNT],
    pub hid_set_protocol_boot: u64,
    pub hid_set_protocol_boot_by_interface: [u64; XHCI_HID_INTERFACE_COUNT],
    pub hid_set_protocol_report: u64,
    pub hid_set_protocol_report_by_interface: [u64; XHCI_HID_INTERFACE_COUNT],
    pub hid_set_idle: u64,
    pub hid_set_idle_by_interface: [u64; XHCI_HID_INTERFACE_COUNT],
    pub hid_set_report: u64,
    pub hid_set_report_by_interface: [u64; XHCI_HID_INTERFACE_COUNT],
    pub clear_endpoint_halt: u64,
    pub unsupported_setup_packets: u64,
    pub unsupported_setup_packets_by_interface: [u64; XHCI_HID_INTERFACE_COUNT],
    pub current_protocol: u8,
    pub current_protocol_by_interface: [u8; XHCI_HID_INTERFACE_COUNT],
    pub last_setup_bm_request_type: u8,
    pub last_setup_request: u8,
    pub last_setup_value: u16,
    pub last_setup_index: u16,
    pub last_setup_length: u16,
    pub last_unsupported_setup_bm_request_type: u8,
    pub last_unsupported_setup_request: u8,
    pub last_unsupported_setup_value: u16,
    pub last_unsupported_setup_index: u16,
    pub last_unsupported_setup_length: u16,
}

impl Default for XhciHidSemanticStats {
    fn default() -> Self {
        Self {
            total_setup_packets: 0,
            hid_report_descriptor_gets: 0,
            hid_report_descriptor_gets_by_interface: [0; XHCI_HID_INTERFACE_COUNT],
            last_hid_report_descriptor_length: 0,
            last_hid_report_descriptor_length_by_interface: [0; XHCI_HID_INTERFACE_COUNT],
            hid_class_descriptor_gets: 0,
            hid_class_descriptor_gets_by_interface: [0; XHCI_HID_INTERFACE_COUNT],
            last_hid_class_descriptor_length: 0,
            last_hid_class_descriptor_length_by_interface: [0; XHCI_HID_INTERFACE_COUNT],
            hid_set_protocol_boot: 0,
            hid_set_protocol_boot_by_interface: [0; XHCI_HID_INTERFACE_COUNT],
            hid_set_protocol_report: 0,
            hid_set_protocol_report_by_interface: [0; XHCI_HID_INTERFACE_COUNT],
            hid_set_idle: 0,
            hid_set_idle_by_interface: [0; XHCI_HID_INTERFACE_COUNT],
            hid_set_report: 0,
            hid_set_report_by_interface: [0; XHCI_HID_INTERFACE_COUNT],
            clear_endpoint_halt: 0,
            unsupported_setup_packets: 0,
            unsupported_setup_packets_by_interface: [0; XHCI_HID_INTERFACE_COUNT],
            current_protocol: XHCI_HID_PROTOCOL_REPORT,
            current_protocol_by_interface: [XHCI_HID_PROTOCOL_REPORT; XHCI_HID_INTERFACE_COUNT],
            last_setup_bm_request_type: 0,
            last_setup_request: 0,
            last_setup_value: 0,
            last_setup_index: 0,
            last_setup_length: 0,
            last_unsupported_setup_bm_request_type: 0,
            last_unsupported_setup_request: 0,
            last_unsupported_setup_value: 0,
            last_unsupported_setup_index: 0,
            last_unsupported_setup_length: 0,
        }
    }
}

impl XhciHidSemanticStats {
    pub const fn has_observations(self) -> bool {
        self.total_setup_packets != 0
            || self.hid_report_descriptor_gets != 0
            || self.hid_class_descriptor_gets != 0
            || self.hid_set_protocol_boot != 0
            || self.hid_set_protocol_report != 0
            || self.hid_set_idle != 0
            || self.hid_set_report != 0
            || self.clear_endpoint_halt != 0
            || self.unsupported_setup_packets != 0
    }

    pub const fn current_protocol_name(self) -> &'static str {
        Self::protocol_name(self.current_protocol)
    }

    pub const fn current_protocol_name_for_interface(self, interface_index: usize) -> &'static str {
        if interface_index < XHCI_HID_INTERFACE_COUNT {
            Self::protocol_name(self.current_protocol_by_interface[interface_index])
        } else {
            "unknown"
        }
    }

    pub const fn protocol_name(protocol: u8) -> &'static str {
        match protocol {
            XHCI_HID_PROTOCOL_BOOT => "boot",
            XHCI_HID_PROTOCOL_REPORT => "report",
            _ => "unknown",
        }
    }
}

impl XhciController {
    pub fn hid_semantic_stats(&self) -> XhciHidSemanticStats {
        self.hid_semantic_stats
    }

    pub(super) fn record_ep0_setup_packet(&mut self, packet: SetupPacket) {
        let stats = &mut self.hid_semantic_stats;
        stats.total_setup_packets += 1;
        stats.last_setup_bm_request_type = packet.bm_request_type;
        stats.last_setup_request = packet.request;
        stats.last_setup_value = packet.value;
        stats.last_setup_index = packet.index;
        stats.last_setup_length = packet.length;
    }

    // `interface` is 0 or 1 in every recorder but the last: usb.rs answers no other.

    pub(super) fn record_hid_report_descriptor_get(&mut self, interface: u16, length: u16) {
        let stats = &mut self.hid_semantic_stats;
        let interface = usize::from(interface);
        stats.hid_report_descriptor_gets += 1;
        stats.last_hid_report_descriptor_length = length;
        stats.hid_report_descriptor_gets_by_interface[interface] += 1;
        stats.last_hid_report_descriptor_length_by_interface[interface] = length;
    }

    pub(super) fn record_hid_class_descriptor_get(&mut self, interface: u16, length: u16) {
        let stats = &mut self.hid_semantic_stats;
        let interface = usize::from(interface);
        stats.hid_class_descriptor_gets += 1;
        stats.last_hid_class_descriptor_length = length;
        stats.hid_class_descriptor_gets_by_interface[interface] += 1;
        stats.last_hid_class_descriptor_length_by_interface[interface] = length;
    }

    pub(super) fn record_hid_set_protocol(&mut self, interface: u16, protocol: u16) {
        let stats = &mut self.hid_semantic_stats;
        let interface = usize::from(interface);
        if protocol == u16::from(XHCI_HID_PROTOCOL_BOOT) {
            stats.hid_set_protocol_boot += 1;
            stats.hid_set_protocol_boot_by_interface[interface] += 1;
        } else {
            stats.hid_set_protocol_report += 1;
            stats.hid_set_protocol_report_by_interface[interface] += 1;
        }
        stats.current_protocol = protocol as u8;
        stats.current_protocol_by_interface[interface] = protocol as u8;
    }

    pub(super) fn record_hid_set_idle(&mut self, interface: u16) {
        self.hid_semantic_stats.hid_set_idle += 1;
        self.hid_semantic_stats.hid_set_idle_by_interface[usize::from(interface)] += 1;
    }

    pub(super) fn record_hid_set_report(&mut self, interface: u16) {
        self.hid_semantic_stats.hid_set_report += 1;
        self.hid_semantic_stats.hid_set_report_by_interface[usize::from(interface)] += 1;
    }

    pub(super) fn record_clear_endpoint_halt(&mut self) {
        self.hid_semantic_stats.clear_endpoint_halt += 1;
    }

    pub(super) fn record_unsupported_setup_packet(&mut self, packet: SetupPacket) {
        let stats = &mut self.hid_semantic_stats;
        stats.unsupported_setup_packets += 1;
        let interface = usize::from(packet.index);
        if packet.bm_request_type & 0x1f == 1 && interface < XHCI_HID_INTERFACE_COUNT {
            stats.unsupported_setup_packets_by_interface[interface] += 1;
        }
        stats.last_unsupported_setup_bm_request_type = packet.bm_request_type;
        stats.last_unsupported_setup_request = packet.request;
        stats.last_unsupported_setup_value = packet.value;
        stats.last_unsupported_setup_index = packet.index;
        stats.last_unsupported_setup_length = packet.length;
    }
}
