//! Transfer Request Block layout and the interrupt-IN transfer descriptor.

use super::{trace::xhci_trace, XhciController};
use crate::fwcfg::GuestMemoryMut;

pub(super) const TRB_SIZE: u64 = 16;
pub(super) const TRB_CYCLE: u32 = 1;
pub(super) const TRB_LINK_TOGGLE_CYCLE: u32 = 1 << 1;
pub(super) const TRB_ISP: u32 = 1 << 2;
pub(super) const TRB_CHAIN: u32 = 1 << 4;
pub(super) const TRB_IOC: u32 = 1 << 5;
pub(super) const TRB_TYPE_SHIFT: u32 = 10;
pub(super) const TRB_TYPE_NORMAL: u32 = 1;
pub(super) const TRB_TYPE_LINK: u32 = 6;
pub(super) const TRB_TYPE_EVENT_DATA: u32 = 7;
pub(super) const TRB_TYPE_TRANSFER_EVENT: u32 = 32;
pub(super) const TRANSFER_EVENT_ED: u32 = 1 << 2;
pub(super) const COMPLETION_CODE_SUCCESS: u32 = 1;
/// For a TD shorter than the requested transfer.
pub(super) const COMPLETION_CODE_SHORT_PACKET: u32 = 13;
pub(super) const COMPLETION_CODE_SHIFT: u32 = 24;
/// Bounds the Link TRBs one doorbell follows, so a guest ring of links ends.
pub(super) const MAX_LINK_TRBS_PER_DOORBELL: usize = 8;

#[derive(Debug, Clone, Copy)]
pub(super) struct Trb {
    pub(super) gpa: u64,
    pub(super) parameter: u64,
    pub(super) status: u32,
    pub(super) control: u32,
}

impl Trb {
    pub(super) const fn has_cycle(&self, cycle: bool) -> bool {
        (self.control & TRB_CYCLE != 0) == cycle
    }

    /// Where a Link TRB points.
    pub(super) const fn link_target(&self) -> u64 {
        self.parameter & !0xf
    }
}

pub(super) fn read_trb(mem: &dyn GuestMemoryMut, gpa: u64) -> Option<Trb> {
    let mut raw = [0u8; TRB_SIZE as usize];
    mem.read_into(gpa, &mut raw).then(|| {
        let raw = u128::from_le_bytes(raw);
        Trb {
            gpa,
            parameter: raw as u64,
            status: (raw >> 64) as u32,
            control: (raw >> 96) as u32,
        }
    })
}

/// The TRB of a TD at `gpa`, or the one the Link TRB there points to: a TD
/// can cross the end of its ring segment between any two of its TRBs.
pub(super) fn read_td_trb(mem: &dyn GuestMemoryMut, gpa: u64) -> Option<Trb> {
    let trb = read_trb(mem, gpa)?;
    if trb_type(trb.control) != TRB_TYPE_LINK {
        return Some(trb);
    }
    read_trb(mem, trb.link_target())
}

pub(super) const fn trb_type(control: u32) -> u32 {
    (control >> TRB_TYPE_SHIFT) & 0x3f
}

/// A Normal TRB that asks for its own completion event, as Linux and EDK2 queue
/// them, one new TRB per report. Windows chains to an Event Data TRB instead.
/// Such a ring is only ever consumed forwards: its base TRB is an old, completed
/// one until the ring wraps, never a re-armed one.
pub(super) const fn is_plain_ioc_normal(trb: &Trb) -> bool {
    trb_type(trb.control) == TRB_TYPE_NORMAL && trb.control & (TRB_IOC | TRB_CHAIN) == TRB_IOC
}

pub(super) const fn trb_transfer_length(status: u32) -> u32 {
    status & 0x1f_ffff
}

pub(super) const fn trb_interrupter_target(status: u32) -> usize {
    (status >> 22) as usize
}

pub(super) const fn transfer_event_control(slot_id: u32, endpoint_id: u32) -> u32 {
    (slot_id << 24) | (endpoint_id << 16) | (TRB_TYPE_TRANSFER_EVENT << TRB_TYPE_SHIFT)
}

/// The Event Data TRB a Normal TRB chains to.
pub(super) struct ChainedEventData {
    pub(super) trb: Trb,
    /// The TD crossed a Link TRB with Toggle Cycle set: the consumer cycle
    /// state flips for every TRB after it.
    pub(super) toggles_cycle: bool,
}

/// When the Normal TRB is the last slot before its segment's Link TRB, the TD
/// crosses the Link TRB and the Event Data TRB is the first slot it points
/// to, in the next cycle pass if the Link TRB toggles the cycle bit.
pub(super) fn read_chained_event_data(
    mem: &dyn GuestMemoryMut,
    normal: &Trb,
    dcs: bool,
) -> Option<ChainedEventData> {
    if normal.control & TRB_CHAIN == 0 {
        return None;
    }
    let mut trb = read_trb(mem, normal.gpa.checked_add(TRB_SIZE)?)?;
    let mut cycle = dcs;
    let mut toggles_cycle = false;
    if trb_type(trb.control) == TRB_TYPE_LINK && trb.has_cycle(cycle) {
        toggles_cycle = trb.control & TRB_LINK_TOGGLE_CYCLE != 0;
        cycle ^= toggles_cycle;
        trb = read_trb(mem, trb.link_target())?;
    }
    if !trb.has_cycle(cycle)
        || trb_type(trb.control) != TRB_TYPE_EVENT_DATA
        || trb.control & TRB_IOC == 0
    {
        return None;
    }
    Some(ChainedEventData { trb, toggles_cycle })
}

impl XhciController {
    /// Writes `report`, cut to the Normal TRB's transfer length, into the
    /// TRB's buffer and posts the TD's Transfer Event for slot 1's
    /// `endpoint_id`. A TD that ends in an Event Data TRB completes with one
    /// Event Data event (ED=1) carrying the bytes written, Short Packet when
    /// the buffer was longer than the report. Otherwise the event points at
    /// the Normal TRB and carries the residual length; its code is Short
    /// Packet for a short TD only if `short_packet_without_event_data`, else
    /// Success. Returns whether the event was posted.
    pub(super) fn fill_interrupt_in_td(
        &mut self,
        mem: &mut dyn GuestMemoryMut,
        endpoint_id: u32,
        normal: &Trb,
        event_data: Option<&ChainedEventData>,
        report: &[u8],
        short_packet_without_event_data: bool,
    ) -> bool {
        let transfer_length = trb_transfer_length(normal.status);
        let written_length = transfer_length.min(report.len() as u32);
        if written_length > 0
            && !mem.write_bytes(normal.parameter, &report[..written_length as usize])
        {
            xhci_trace!("EP{endpoint_id} report write failed trb={normal:x?}");
            return false;
        }
        let completion_code = if written_length < transfer_length {
            COMPLETION_CODE_SHORT_PACKET
        } else {
            COMPLETION_CODE_SUCCESS
        };
        let event_control = transfer_event_control(1, endpoint_id);
        match event_data {
            Some(event_data) => self.post_event_to_interrupter(
                mem,
                trb_interrupter_target(event_data.trb.status),
                event_data.trb.parameter,
                (completion_code << COMPLETION_CODE_SHIFT) | written_length,
                event_control | TRANSFER_EVENT_ED,
            ),
            None => {
                let code = if short_packet_without_event_data {
                    completion_code
                } else {
                    COMPLETION_CODE_SUCCESS
                };
                self.post_event_to_interrupter(
                    mem,
                    trb_interrupter_target(normal.status),
                    normal.gpa,
                    (code << COMPLETION_CODE_SHIFT) | (transfer_length - written_length),
                    event_control,
                )
            }
        }
    }
}
