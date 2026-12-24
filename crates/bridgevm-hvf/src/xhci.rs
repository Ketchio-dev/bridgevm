use crate::fwcfg::GuestMemoryMut;
use crate::msix::MsixTable;
use crate::pcie::{XHCI_MSIX_PBA_OFFSET, XHCI_MSIX_TABLE_OFFSET};

mod commands;
mod control;
mod dci3_rearm;
mod device_context;
mod event;
mod hid_endpoint;
mod hid_semantics;
mod interrupt_in;
mod interrupt_pointer;
mod interrupts;
mod lifecycle;
mod pointer_input_report;
mod ports;
mod registers;
mod setup_input_report;
mod snapshot;
mod trace;
mod trb;
mod usb;
mod usb_descriptors;

pub use hid_semantics::{
    XhciHidSemanticStats, XHCI_HID_BOOT_KEYBOARD_REPORT_BYTES, XHCI_HID_PROTOCOL_BOOT,
    XHCI_HID_PROTOCOL_REPORT,
};
pub use pointer_input_report::{
    PointerInputAction, PointerPosition, XhciPointerInputQueueError, XhciPointerInputReportStats,
    XHCI_HID_ABSOLUTE_POINTER_REPORT_BYTES,
};
use ports::{PortState, XHCI_PORT_COUNT};
pub use setup_input_report::{
    SetupInputAction, XhciSetupInputQueueError, XhciSetupInputReportStats,
};

pub const XHCI_CAP_LENGTH: u8 = 0x40;

const USB_CMD_OFFSET: u64 = XHCI_CAP_LENGTH as u64;
const USB_STS_OFFSET: u64 = USB_CMD_OFFSET + 4;
const USB_CMD_RS: u32 = 1 << 0;
const USB_CMD_HCRST: u32 = 1 << 1;
const USB_STS_HCH: u32 = 1 << 0;

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct XhciEventLifecycleStats {
    pub event_post_attempts: u64,
    pub event_post_successes: u64,
    pub event_post_failures: u64,
    pub command_completion_event_posts: u64,
    pub transfer_event_posts: u64,
    pub port_status_change_event_posts: u64,
    pub erdp_updates: u64,
    pub erdp_ehb_consumed: u64,
    pub last_erdp: u64,
    pub last_event_interrupter: usize,
    pub last_event_gpa: u64,
    pub last_event_parameter: u64,
    pub last_event_status: u32,
    pub last_event_control: u32,
}

#[derive(Debug, Clone)]
pub struct XhciController {
    msix: MsixTable,
    ports: [PortState; XHCI_PORT_COUNT],
    usb_command: u32,
    dnctrl: u32,
    crcr: u64,
    command_dequeue: u64,
    command_cycle: bool,
    dcbaap: u64,
    config: u32,
    interrupters: [event::Interrupter; event::XHCI_INTERRUPTER_COUNT],
    pending_interrupter_bits: u32,
    pending_enabled_interrupter_bits: u32,
    /// USBSTS.EINT after an MSI-X message cleared the IMAN.IP behind it.
    event_interrupt: bool,
    port_status_change_pending: bool,
    hid_endpoints: [hid_endpoint::HidEndpoint; 2],
    slot1_ep0_dequeue: u64,
    slot1_ep0_dcs: bool,
    slot1_dci3_dequeue: u64,
    slot1_dci3_ring_base: u64,
    slot1_dci3_dcs: bool,
    slot1_dci3_two_entry_queue_rearm: bool,
    slot1_dci3_last_dequeue: u64,
    slot1_dci3_last_dcs: bool,
    slot1_dci3_last_ring_base: u64,
    slot1_dci5_dequeue: u64,
    slot1_dci5_ring_base: u64,
    slot1_dci5_dcs: bool,
    boot_keyboard_report_queue: setup_input_report::BootKeyboardReportQueue,
    /// Set by the platform during a guest access while report pacing is on:
    /// DCI3 then NAKs, and the platform's own drain sends the next report.
    pub(crate) hold_keyboard_reports: bool,
    setup_input_report_stats: XhciSetupInputReportStats,
    pointer_input_report_queue: pointer_input_report::PointerInputReportQueue,
    pointer_input_report_stats: XhciPointerInputReportStats,
    event_lifecycle_stats: XhciEventLifecycleStats,
    hid_semantic_stats: XhciHidSemanticStats,
    usb_configuration: u8,
}

impl XhciController {
    pub fn mmio_read(&self, offset: u64, size: u8) -> u64 {
        let msix = self
            .msix
            .bar_read(XHCI_MSIX_TABLE_OFFSET, XHCI_MSIX_PBA_OFFSET, offset, size);
        if let Some(value) = msix {
            return value;
        }
        let mut value = 0u64;
        for byte in 0..u64::from(size.min(8)) {
            value |= u64::from(self.register_byte(offset + byte)) << (byte * 8);
        }
        value
    }

    pub fn mmio_write(&mut self, offset: u64, size: u8, value: u64) -> bool {
        if self.msix.bar_write(
            XHCI_MSIX_TABLE_OFFSET,
            XHCI_MSIX_PBA_OFFSET,
            offset,
            size,
            value,
        ) {
            return false;
        }
        let bytes = &value.to_le_bytes()[..usize::from(size.min(8))];
        let end = offset + bytes.len() as u64;
        let mut port_status_change_generated = false;
        for dword in (offset & !3..end).step_by(4) {
            // USBSTS is write-1-to-clear: bytes the guest did not write count as
            // zeros, or the EINT it reads there would acknowledge itself.
            let old = if dword == USB_STS_OFFSET {
                0
            } else {
                self.read_dword(dword)
            };
            let mut merged = old.to_le_bytes();
            for at in dword.max(offset)..(dword + 4).min(end) {
                merged[(at - dword) as usize] = bytes[(at - offset) as usize];
            }
            port_status_change_generated |= self.write_dword(dword, u32::from_le_bytes(merged));
        }
        port_status_change_generated
    }

    pub fn mmio_write_with_mem(
        &mut self,
        offset: u64,
        size: u8,
        value: u64,
        mem: &mut dyn GuestMemoryMut,
    ) -> bool {
        let event_ring_programming_write = event::is_event_ring_programming_write(offset, size);
        // Covers a guest that wrote ERSTBA's low dword last.
        let run_write = offset == USB_CMD_OFFSET && value & u64::from(USB_CMD_RS) != 0;
        let port_status_change_generated = self.mmio_write(offset, size, value);
        if port_status_change_generated {
            self.mark_port_status_change_pending();
        }
        let mut interrupt =
            if event_ring_programming_write || run_write || port_status_change_generated {
                self.post_pending_port_status_change_event(mem)
            } else {
                false
            };
        if commands::is_command_doorbell(offset, size) {
            interrupt |= self.process_command_doorbell(mem);
            return interrupt;
        }
        if commands::is_slot_doorbell(offset, size) {
            interrupt |= self.process_slot_doorbell(value, mem);
            return interrupt;
        }
        if self.has_queued_setup_input_report() {
            interrupt |= self.process_queued_dci3_input(mem);
        }
        interrupt
    }
}

#[cfg(test)]
mod address_context_bsr_tests;
#[cfg(test)]
mod address_context_tests;
#[cfg(test)]
mod command_tests;
#[cfg(test)]
mod config_descriptor_tests;
#[cfg(test)]
mod configure_endpoint_pointer_drain_tests;
#[cfg(test)]
mod configure_endpoint_pointer_tests;
#[cfg(test)]
mod configure_endpoint_setup_input_event_data_tests;
#[cfg(test)]
mod configure_endpoint_setup_input_no_endpoint_tests;
#[cfg(test)]
mod configure_endpoint_setup_input_post_hcrst_tests;
#[cfg(test)]
mod configure_endpoint_setup_input_readdress_tests;
#[cfg(test)]
mod configure_endpoint_setup_input_set_dequeue_tests;
#[cfg(test)]
mod configure_endpoint_setup_input_tests;
#[cfg(test)]
mod configure_endpoint_tests;
#[cfg(test)]
mod dci3_rearm_tests;
#[cfg(test)]
mod disable_slot_tests;
#[cfg(test)]
mod ep0_clear_feature_tests;
#[cfg(test)]
mod ep0_completion_link_tests;
#[cfg(test)]
mod ep0_enumeration_tests;
#[cfg(test)]
mod ep0_link_tests;
#[cfg(test)]
mod ep0_overflow_tests;
#[cfg(test)]
mod event_tests;
#[cfg(test)]
mod hid_pointer_descriptor_tests;
#[cfg(test)]
mod hid_report_descriptor_tests;
#[cfg(test)]
mod hid_semantic_stats_test_support;
#[cfg(test)]
mod hid_semantic_stats_tests;
#[cfg(test)]
mod hid_stop_tests;
#[cfg(test)]
mod hid_unsupported_semantic_stats_tests;
#[cfg(test)]
mod interrupt_link_tests;
#[cfg(test)]
mod interrupter_msix_autoclear_tests;
#[cfg(test)]
mod key_hold_tests;
#[cfg(test)]
mod linux_hid_tests;
#[cfg(test)]
mod msix_tests;
#[cfg(test)]
mod platform_keyboard_pacing_tests;
#[cfg(test)]
mod platform_pointer_pacing_tests;
#[cfg(test)]
mod platform_setup_input_cycle_drain_tests;
#[cfg(test)]
mod platform_setup_input_late_drain_tests;
#[cfg(test)]
mod platform_setup_input_post_fire_kick_tests;
#[cfg(test)]
mod platform_setup_input_support;
#[cfg(test)]
mod platform_setup_input_tests;
#[cfg(test)]
mod platform_test_support;
#[cfg(test)]
mod platform_tests;
#[cfg(test)]
mod port_link_state_tests;
#[cfg(test)]
mod port_reset_change_tests;
#[cfg(test)]
mod set_configuration_msix_tests;
#[cfg(test)]
mod set_configuration_tests;
#[cfg(test)]
mod set_protocol_tests;
#[cfg(test)]
mod snapshot_tests;
#[cfg(test)]
mod stop_endpoint_tests;
#[cfg(test)]
mod test_support;
#[cfg(test)]
mod tests;
#[cfg(test)]
mod transfer_prefix_tests;
#[cfg(test)]
mod transfer_tests;
