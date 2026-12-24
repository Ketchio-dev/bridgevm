use crate::fwcfg::GuestMemoryMut;

use super::{
    trace::xhci_trace,
    trb::{trb_type, COMPLETION_CODE_SUCCESS, TRB_CYCLE, TRB_SIZE, TRB_TYPE_TRANSFER_EVENT},
    XhciController, USB_CMD_CRS, USB_CMD_RS, USB_STS_HCH, USB_STS_SRE,
};

pub(super) const USB_STS_EINT: u32 = 1 << 3;
pub(super) const IMAN_INTERRUPT_PENDING: u32 = 1 << 0;

/// HCSPARAMS1 advertises 16 interrupters. Windows bootmgr programs interrupter
/// 1 for transfers while commands and port changes stay on interrupter 0.
pub(super) const XHCI_INTERRUPTER_COUNT: usize = 16;

const ERDP_EHB: u32 = 1 << 3;
pub(super) const IMAN_INTERRUPT_ENABLE: u32 = 1 << 1;
const PORT_STATUS_CHANGE_EVENT_PORT_ID: u64 = 1 << 24;
const TRB_TYPE_PORT_STATUS_CHANGE_EVENT: u32 = 34;
pub(super) const TRB_TYPE_COMMAND_COMPLETION_EVENT: u32 = 33;
const EVENT_RING_PROGRAMMING_START: u64 = 0x1028;
const EVENT_RING_PROGRAMMING_END: u64 = 0x1038;
const ERSTBA_LOW: u64 = 0x1030;
const PRIMARY_INTERRUPTER: usize = 0;

#[derive(Debug, Clone, Copy)]
pub(super) struct Interrupter {
    pub(super) iman: u32,
    pub(super) imod: u32,
    pub(super) erstsz: u32,
    pub(super) erstba: u64,
    pub(super) erdp: u64,
    pub(super) event_handler_busy: bool,
    pub(super) event_enqueue: u32,
    pub(super) event_cycle: bool,
}

impl Interrupter {
    pub(super) const fn new() -> Self {
        Self {
            iman: 0,
            imod: 0,
            erstsz: 0,
            erstba: 0,
            erdp: 0,
            event_handler_busy: false,
            event_enqueue: 0,
            event_cycle: true,
        }
    }
}

/// Whether a write can have made the primary event ring usable. The low dword of
/// ERSTBA alone cannot: Linux writes the high one next, and until then the address
/// may be wrong and the ring is about to restart.
pub(super) fn is_event_ring_programming_write(offset: u64, size: u8) -> bool {
    if offset == ERSTBA_LOW && size == 4 {
        return false;
    }
    let end = offset.saturating_add(u64::from(size.min(8)));
    offset < EVENT_RING_PROGRAMMING_END && end > EVENT_RING_PROGRAMMING_START
}

impl XhciController {
    pub(super) fn write_iman(&mut self, index: usize, value: u32) {
        let old_iman = self.interrupters[index].iman;
        let pending = if value & IMAN_INTERRUPT_PENDING != 0 {
            0
        } else {
            old_iman & IMAN_INTERRUPT_PENDING
        };
        self.interrupters[index].iman = pending | (value & IMAN_INTERRUPT_ENABLE);
        self.refresh_interrupter_pending_bits(index);
    }

    pub(super) fn usb_status(&self) -> u32 {
        let event_interrupt = if self.event_interrupt || self.pending_interrupter_bits != 0 {
            USB_STS_EINT
        } else {
            0
        };
        let halted = if self.usb_command & USB_CMD_RS == 0 {
            USB_STS_HCH
        } else {
            0
        };
        // The event ring position is not saved for a guest that sleeps, so its
        // restore reports an error, as QEMU's does: the driver then resets the
        // controller instead of waiting for events that land elsewhere.
        let restore_error = if self.usb_command & USB_CMD_CRS != 0 {
            USB_STS_SRE
        } else {
            0
        };
        halted | restore_error | event_interrupt
    }

    pub(super) fn set_interrupter_pending(&mut self, index: usize) {
        self.interrupters[index].iman |= IMAN_INTERRUPT_PENDING;
        self.refresh_interrupter_pending_bits(index);
    }

    pub(super) fn clear_interrupter_pending(&mut self, index: usize) {
        self.interrupters[index].iman &= !IMAN_INTERRUPT_PENDING;
        self.refresh_interrupter_pending_bits(index);
    }

    /// Interrupter `index`'s MSI-X message was sent: IMAN.IP clears by itself
    /// (xHCI 4.17.5), but USBSTS.EINT stays set until the guest writes it back.
    /// Linux's handler returns IRQ_NONE when it reads EINT clear.
    pub(super) fn interrupter_message_sent(&mut self, index: usize) {
        self.clear_interrupter_pending(index);
        self.event_interrupt = true;
    }

    fn refresh_interrupter_pending_bits(&mut self, index: usize) {
        let bit = 1 << index;
        let iman = self.interrupters[index].iman;
        if iman & IMAN_INTERRUPT_PENDING != 0 {
            self.pending_interrupter_bits |= bit;
        } else {
            self.pending_interrupter_bits &= !bit;
        }
        if iman & (IMAN_INTERRUPT_PENDING | IMAN_INTERRUPT_ENABLE)
            == (IMAN_INTERRUPT_PENDING | IMAN_INTERRUPT_ENABLE)
        {
            self.pending_enabled_interrupter_bits |= bit;
        } else {
            self.pending_enabled_interrupter_bits &= !bit;
        }
    }

    pub(super) fn reset_event_ring(&mut self, index: usize) {
        let interrupter = &mut self.interrupters[index];
        interrupter.event_enqueue = 0;
        interrupter.event_handler_busy = false;
        interrupter.event_cycle = true;
    }

    pub(super) fn mark_port_status_change_pending(&mut self) {
        self.port_status_change_pending = true;
    }

    pub(super) fn post_pending_port_status_change_event(
        &mut self,
        mem: &mut dyn GuestMemoryMut,
    ) -> bool {
        if !self.port_status_change_pending {
            return false;
        }
        let posted = self.post_event(
            mem,
            PORT_STATUS_CHANGE_EVENT_PORT_ID,
            // Always Success (xHCI 6.4.2.3); Linux warns about anything else.
            COMPLETION_CODE_SUCCESS << 24,
            TRB_TYPE_PORT_STATUS_CHANGE_EVENT << 10,
        );
        if posted {
            self.port_status_change_pending = false;
        }
        posted
    }

    pub(super) fn erdp_low(&self, index: usize) -> u32 {
        let interrupter = &self.interrupters[index];
        let busy = if interrupter.event_handler_busy {
            ERDP_EHB
        } else {
            0
        };
        ((interrupter.erdp as u32) & !ERDP_EHB) | busy
    }

    pub(super) fn write_erdp_low(&mut self, index: usize, value: u32) {
        let next_erdp =
            (self.interrupters[index].erdp & !0xffff_ffff) | u64::from(value & !ERDP_EHB);
        self.record_erdp_update(next_erdp);
        if value & ERDP_EHB != 0 {
            self.event_lifecycle_stats.erdp_ehb_consumed += 1;
            self.interrupters[index].event_handler_busy = false;
            self.clear_interrupter_pending(index);
            xhci_trace!("ERDP EHB consumed erdp{index}={next_erdp:#x}");
        }
        self.interrupters[index].erdp = next_erdp;
    }

    pub(super) fn write_erdp_high(&mut self, index: usize, value: u32) {
        let next_erdp = (self.interrupters[index].erdp & 0xffff_ffff) | (u64::from(value) << 32);
        self.record_erdp_update(next_erdp);
        self.interrupters[index].erdp = next_erdp;
    }

    pub(super) fn post_event(
        &mut self,
        mem: &mut dyn GuestMemoryMut,
        parameter: u64,
        status: u32,
        control_without_cycle: u32,
    ) -> bool {
        self.post_event_to_interrupter(
            mem,
            PRIMARY_INTERRUPTER,
            parameter,
            status,
            control_without_cycle,
        )
    }

    pub(super) fn post_event_to_interrupter(
        &mut self,
        mem: &mut dyn GuestMemoryMut,
        index: usize,
        parameter: u64,
        status: u32,
        control_without_cycle: u32,
    ) -> bool {
        // An interrupter target beyond the modeled set falls back to the
        // primary interrupter rather than dropping the event silently.
        let index = if index < XHCI_INTERRUPTER_COUNT {
            index
        } else {
            PRIMARY_INTERRUPTER
        };
        self.event_lifecycle_stats.event_post_attempts += 1;
        let interrupter = self.interrupters[index];
        let mut erst = [0u8; 16];
        if interrupter.erstsz == 0 || !mem.read_into(interrupter.erstba, &mut erst) {
            xhci_trace!("event not posted, no segment table: {interrupter:x?}");
            self.event_lifecycle_stats.event_post_failures += 1;
            return false;
        }
        let erst = u128::from_le_bytes(erst);
        let (segment_base, segment_trbs) = (erst as u64, (erst >> 64) as u32);
        let enqueue_offset = u64::from(interrupter.event_enqueue) * TRB_SIZE;
        let Some(event_gpa) = segment_base
            .checked_add(enqueue_offset)
            .filter(|_| segment_base != 0 && interrupter.event_enqueue < segment_trbs)
        else {
            xhci_trace!(
                "event not posted, segment {segment_base:#x}+{segment_trbs}: {interrupter:x?}"
            );
            self.event_lifecycle_stats.event_post_failures += 1;
            return false;
        };
        let control = control_without_cycle
            | if interrupter.event_cycle {
                TRB_CYCLE
            } else {
                0
            };
        let mut event = [0u8; TRB_SIZE as usize];
        event[0..8].copy_from_slice(&parameter.to_le_bytes());
        event[8..12].copy_from_slice(&status.to_le_bytes());
        event[12..16].copy_from_slice(&control.to_le_bytes());
        // The guest drains every event TRB whose cycle bit matches, then reads its parameter and
        // status and any data the transfer moved. Other cores may see our stores out of order
        // (Apple silicon is weakly ordered), so the dword holding the cycle bit goes last, after
        // a release fence that orders every earlier store before it.
        let stored = mem.write_bytes(event_gpa, &event[..12]) && {
            std::sync::atomic::fence(std::sync::atomic::Ordering::Release);
            mem.write_bytes(event_gpa + 12, &event[12..])
        };
        if !stored {
            xhci_trace!("event not posted, write to {event_gpa:#x} failed");
            self.event_lifecycle_stats.event_post_failures += 1;
            return false;
        }
        let interrupter = &mut self.interrupters[index];
        interrupter.event_enqueue += 1;
        if interrupter.event_enqueue == segment_trbs {
            interrupter.event_enqueue = 0;
            interrupter.event_cycle = !interrupter.event_cycle;
        }
        interrupter.event_handler_busy = true;
        self.set_interrupter_pending(index);
        xhci_trace!(
            "event interrupter={index} gpa={event_gpa:#x} parameter={parameter:#x} status={status:#010x} control={control:#010x}"
        );
        let stats = &mut self.event_lifecycle_stats;
        stats.event_post_successes += 1;
        match trb_type(control) {
            TRB_TYPE_TRANSFER_EVENT => stats.transfer_event_posts += 1,
            TRB_TYPE_COMMAND_COMPLETION_EVENT => stats.command_completion_event_posts += 1,
            _ => stats.port_status_change_event_posts += 1,
        }
        stats.last_event_interrupter = index;
        stats.last_event_gpa = event_gpa;
        stats.last_event_parameter = parameter;
        stats.last_event_status = status;
        stats.last_event_control = control;
        true
    }

    pub fn event_lifecycle_stats(&self) -> super::XhciEventLifecycleStats {
        self.event_lifecycle_stats
    }

    fn record_erdp_update(&mut self, erdp: u64) {
        self.event_lifecycle_stats.erdp_updates += 1;
        self.event_lifecycle_stats.last_erdp = erdp;
    }
}
