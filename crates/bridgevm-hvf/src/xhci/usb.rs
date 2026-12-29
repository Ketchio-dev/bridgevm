pub(super) use super::usb_descriptors::CONFIGURATION_DESCRIPTOR;
use super::usb_descriptors::{
    DEVICE_DESCRIPTOR, GAMEPAD_CONFIGURATION, GAMEPAD_REPORT_DESCRIPTOR,
    HID_KEYBOARD_CLASS_DESCRIPTOR, HID_POINTER_CLASS_DESCRIPTOR, HID_POINTER_REPORT_DESCRIPTOR,
    HID_REPORT_DESCRIPTOR, STRING0_DESCRIPTOR,
};

const USB_REQUEST_GET_STATUS: u8 = 0x00;
const USB_REQUEST_CLEAR_FEATURE: u8 = 0x01;
const USB_REQUEST_GET_DESCRIPTOR: u8 = 0x06;
const USB_REQUEST_GET_CONFIGURATION: u8 = 0x08;
const USB_REQUEST_SET_CONFIGURATION: u8 = 0x09;
const USB_REQUEST_HID_SET_REPORT: u8 = 0x09;
const USB_REQUEST_HID_SET_IDLE: u8 = 0x0a;
const USB_REQUEST_HID_SET_PROTOCOL: u8 = 0x0b;
const USB_REQUEST_TYPE_DEVICE_TO_HOST_STANDARD_DEVICE: u8 = 0x80;
const USB_REQUEST_TYPE_DEVICE_TO_HOST_STANDARD_INTERFACE: u8 = 0x81;
const USB_REQUEST_TYPE_HOST_TO_DEVICE_STANDARD_DEVICE: u8 = 0x00;
const USB_REQUEST_TYPE_HOST_TO_DEVICE_STANDARD_ENDPOINT: u8 = 0x02;
const USB_REQUEST_TYPE_HOST_TO_DEVICE_CLASS_INTERFACE: u8 = 0x21;
const USB_FEATURE_ENDPOINT_HALT: u16 = 0x0000;
const USB_ENDPOINT_ADDRESS_DCI3_INTERRUPT_IN: u16 = 0x0081;
const USB_ENDPOINT_ADDRESS_DCI5_INTERRUPT_IN: u16 = 0x0082;
const USB_DESCRIPTOR_TYPE_DEVICE: u8 = 1;
const USB_DESCRIPTOR_TYPE_CONFIGURATION: u8 = 2;
const USB_DESCRIPTOR_TYPE_STRING: u8 = 3;
const USB_DESCRIPTOR_TYPE_HID: u8 = 0x21;
const USB_DESCRIPTOR_TYPE_HID_REPORT: u8 = 0x22;

#[derive(Clone, Copy)]
pub(super) struct SetupPacket {
    pub(super) bm_request_type: u8,
    pub(super) request: u8,
    pub(super) value: u16,
    pub(super) index: u16,
    pub(super) length: u16,
}

pub(super) fn parse_setup_packet(parameter: u64) -> SetupPacket {
    let bytes = parameter.to_le_bytes();
    SetupPacket {
        bm_request_type: bytes[0],
        request: bytes[1],
        value: u16::from_le_bytes([bytes[2], bytes[3]]),
        index: u16::from_le_bytes([bytes[4], bytes[5]]),
        length: u16::from_le_bytes([bytes[6], bytes[7]]),
    }
}

/// The data stage's bytes for a request the HID device answers.
pub(super) fn data_in_for_setup_packet(
    packet: SetupPacket,
    controller: &super::XhciController,
) -> Option<&[u8]> {
    if let Some(data) = controller.camera.as_ref().and_then(|c| c.data_in(packet)) {
        return Some(data);
    }
    let get_configuration = packet.bm_request_type
        == USB_REQUEST_TYPE_DEVICE_TO_HOST_STANDARD_DEVICE
        && packet.request == USB_REQUEST_GET_CONFIGURATION
        && packet.value == 0
        && packet.index == 0
        && packet.length == 1;
    if get_configuration {
        return Some(std::slice::from_ref(&controller.usb_configuration));
    }
    // GET_STATUS: bus-powered, no remote wakeup.
    let get_status = packet.bm_request_type == USB_REQUEST_TYPE_DEVICE_TO_HOST_STANDARD_DEVICE
        && packet.request == USB_REQUEST_GET_STATUS
        && packet.value == 0
        && packet.index == 0
        && packet.length == 2;
    if get_status {
        return Some(&[0, 0]);
    }
    // HID GET_REPORT (input, no report ID).
    if (
        packet.bm_request_type,
        packet.request,
        packet.value,
        packet.index,
    ) == (0xa1, 1, 0x0100, 2)
    {
        return Some(&controller.gamepad.as_ref()?.report.0);
    }
    descriptor_for_setup_packet(packet, controller.gamepad.is_some())
}

/// The string request Windows makes once per new device. Its first boot was
/// 0.7-1.0 s slower with a stall than with no answer.
pub(super) fn is_microsoft_os_string_request(packet: SetupPacket) -> bool {
    packet.request == USB_REQUEST_GET_DESCRIPTOR && packet.value == 0x03ee
}

pub(super) fn is_supported_setup_packet(
    packet: SetupPacket,
    controller: &super::XhciController,
) -> bool {
    controller
        .camera
        .as_ref()
        .is_some_and(|c| c.sets_stream(packet) || c.acknowledges(packet))
        || set_configuration_value(packet).is_some()
        || is_request_without_effect(packet, controller.gamepad.is_some())
        || is_hid_set_report_request(packet)
        || data_in_for_setup_packet(packet, controller).is_some()
}

/// Requests that are only acknowledged: this device keeps no state for them.
pub(super) fn is_request_without_effect(packet: SetupPacket, gamepad: bool) -> bool {
    is_hid_set_protocol_request(packet)
        || is_hid_set_idle_request(packet, gamepad)
        || is_clear_endpoint_halt_request(packet, gamepad)
}

fn descriptor_for_setup_packet(packet: SetupPacket, gamepad: bool) -> Option<&'static [u8]> {
    let [descriptor_index, descriptor_type] = packet.value.to_le_bytes();
    if packet.request != USB_REQUEST_GET_DESCRIPTOR || descriptor_index != 0 {
        return None;
    }
    const DEVICE: u8 = USB_REQUEST_TYPE_DEVICE_TO_HOST_STANDARD_DEVICE;
    const INTERFACE: u8 = USB_REQUEST_TYPE_DEVICE_TO_HOST_STANDARD_INTERFACE;
    Some(
        match (packet.bm_request_type, descriptor_type, packet.index) {
            (DEVICE, USB_DESCRIPTOR_TYPE_DEVICE, 0) => &DEVICE_DESCRIPTOR,
            (DEVICE, USB_DESCRIPTOR_TYPE_CONFIGURATION, 0) if gamepad => &GAMEPAD_CONFIGURATION,
            (DEVICE, USB_DESCRIPTOR_TYPE_CONFIGURATION, 0) => &CONFIGURATION_DESCRIPTOR,
            (DEVICE, USB_DESCRIPTOR_TYPE_STRING, 0) => &STRING0_DESCRIPTOR,
            (INTERFACE, USB_DESCRIPTOR_TYPE_HID_REPORT, 0) => &HID_REPORT_DESCRIPTOR,
            (INTERFACE, USB_DESCRIPTOR_TYPE_HID_REPORT, 1) => &HID_POINTER_REPORT_DESCRIPTOR,
            (INTERFACE, USB_DESCRIPTOR_TYPE_HID_REPORT, 2) if gamepad => GAMEPAD_REPORT_DESCRIPTOR,
            (INTERFACE, USB_DESCRIPTOR_TYPE_HID, 2) if gamepad => &GAMEPAD_CONFIGURATION[68..77],
            (INTERFACE, USB_DESCRIPTOR_TYPE_HID, 0) => &HID_KEYBOARD_CLASS_DESCRIPTOR,
            (INTERFACE, USB_DESCRIPTOR_TYPE_HID, 1) => &HID_POINTER_CLASS_DESCRIPTOR,
            _ => return None,
        },
    )
}

pub(super) fn set_configuration_value(packet: SetupPacket) -> Option<u8> {
    if packet.bm_request_type != USB_REQUEST_TYPE_HOST_TO_DEVICE_STANDARD_DEVICE
        || packet.request != USB_REQUEST_SET_CONFIGURATION
        || packet.index != 0
        || packet.length != 0
    {
        return None;
    }
    (packet.value <= 1).then_some(packet.value as u8)
}

fn is_hid_set_protocol_request(packet: SetupPacket) -> bool {
    packet.bm_request_type == USB_REQUEST_TYPE_HOST_TO_DEVICE_CLASS_INTERFACE
        && packet.request == USB_REQUEST_HID_SET_PROTOCOL
        && packet.value <= 1
        && matches!(packet.index, 0 | 1)
        && packet.length == 0
}

/// CLEAR_FEATURE(ENDPOINT_HALT) on the interrupt-IN endpoints (standard,
/// endpoint recipient, no data). Windows issues this to un-halt / reset the
/// keyboard or pointer interrupt endpoint; a STALL here is a device fault. The USB spec
/// also resets the endpoint's data toggle to DATA0 on this request.
fn is_clear_endpoint_halt_request(packet: SetupPacket, gamepad: bool) -> bool {
    packet.bm_request_type == USB_REQUEST_TYPE_HOST_TO_DEVICE_STANDARD_ENDPOINT
        && packet.request == USB_REQUEST_CLEAR_FEATURE
        && packet.value == USB_FEATURE_ENDPOINT_HALT
        && (matches!(
            packet.index,
            USB_ENDPOINT_ADDRESS_DCI3_INTERRUPT_IN | USB_ENDPOINT_ADDRESS_DCI5_INTERRUPT_IN
        ) || (gamepad && packet.index == 0x83))
        && packet.length == 0
}

/// HID SET_IDLE (class-interface OUT, no data). Windows sends this during
/// keyboard enumeration and treats a STALL as a device fault, resetting and
/// re-enumerating the keyboard. `value` carries duration<<8 | reportId, which
/// this stateless model accepts and acknowledges without storing.
fn is_hid_set_idle_request(packet: SetupPacket, gamepad: bool) -> bool {
    packet.bm_request_type == USB_REQUEST_TYPE_HOST_TO_DEVICE_CLASS_INTERFACE
        && packet.request == USB_REQUEST_HID_SET_IDLE
        && (matches!(packet.index, 0 | 1) || (gamepad && packet.index == 2))
        && packet.length == 0
}

pub(super) fn is_hid_set_report_request(packet: SetupPacket) -> bool {
    packet.bm_request_type == USB_REQUEST_TYPE_HOST_TO_DEVICE_CLASS_INTERFACE
        && packet.request == USB_REQUEST_HID_SET_REPORT
        && packet.value == 0x0200
        && matches!(packet.index, 0 | 1)
        && packet.length == 1
}
