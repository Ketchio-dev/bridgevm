use crate::fwcfg::GuestMemoryMut;

use super::{
    trb::{
        is_plain_ioc_normal, read_trb, trb_type, MAX_LINK_TRBS_PER_DOORBELL, TRB_SIZE,
        TRB_TYPE_LINK, TRB_TYPE_NORMAL,
    },
    XhciController,
};

const MIN_REUSABLE_DCI3_RING_TRBS: u64 = 4;
const MIN_DELAYED_REUSABLE_DCI3_RING_TRBS: u64 = 2;

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Dci3RearmPolicy {
    AfterDoorbell,
    ReusableQueueDrain,
}

/// Whether the first TRB of the ring at `gpa` that is not a Link TRB is a plain
/// IOC Normal one.
pub(super) fn starts_with_plain_ioc_normal(mem: &dyn GuestMemoryMut, mut gpa: u64) -> bool {
    for _ in 0..MAX_LINK_TRBS_PER_DOORBELL {
        let Some(trb) = read_trb(mem, gpa) else {
            return false;
        };
        if trb_type(trb.control) != TRB_TYPE_LINK {
            return is_plain_ioc_normal(&trb);
        }
        gpa = trb.link_target();
    }
    false
}

impl XhciController {
    /// Rewinds a reused DCI3 ring to its base when a queued report is waiting.
    /// Returns whether the ring walk goes on.
    pub(super) fn rearm_slot1_dci3_to_ring_base_if_queued(
        &mut self,
        mem: &dyn GuestMemoryMut,
        policy: Dci3RearmPolicy,
    ) -> bool {
        let base = self.slot1_dci3_ring_base;
        if !self.has_queued_setup_input_report()
            || base == 0
            || starts_with_plain_ioc_normal(mem, base)
        {
            return false;
        }
        let draining = policy == Dci3RearmPolicy::ReusableQueueDrain;
        let two_entry = draining && self.slot1_dci3_two_entry_queue_rearm;
        let at_base = self.slot1_dci3_dequeue == base;
        if at_base {
            if !draining {
                return false;
            }
        } else {
            let minimum = match (draining, two_entry) {
                (false, _) => 1,
                (true, true) => MIN_DELAYED_REUSABLE_DCI3_RING_TRBS,
                (true, false) => MIN_REUSABLE_DCI3_RING_TRBS,
            };
            if self.consumed_slot1_dci3_ring_trbs() < minimum {
                return false;
            }
        }
        let Some(trb) = read_trb(mem, base) else {
            return false;
        };
        // At the base an unchanged cycle means nothing was reposted; past it, a
        // changed one does.
        if !two_entry && trb.has_cycle(self.slot1_dci3_dcs) == at_base {
            return false;
        }
        if matches!(trb_type(trb.control), TRB_TYPE_LINK | TRB_TYPE_NORMAL) {
            self.slot1_dci3_dcs = trb.has_cycle(true);
            self.slot1_dci3_dequeue = base;
            return true;
        }
        two_entry
            && self.slot1_dci3_last_dequeue != 0
            && self.slot1_dci3_last_dequeue != base
            && self.slot1_dci3_last_ring_base == base
            && self.reacquire_slot1_dci3_from_dequeue(
                mem,
                self.slot1_dci3_last_dequeue,
                self.slot1_dci3_last_dcs,
            )
    }

    pub(super) fn arm_two_entry_dci3_queue_rearm_if_consumed(&mut self) {
        self.slot1_dci3_two_entry_queue_rearm = self.slot1_dci3_two_entry_queue_rearm
            || self.consumed_slot1_dci3_ring_trbs() >= MIN_DELAYED_REUSABLE_DCI3_RING_TRBS;
    }

    /// Whole TRBs between the ring base and the dequeue pointer.
    fn consumed_slot1_dci3_ring_trbs(&self) -> u64 {
        if self.slot1_dci3_ring_base == 0 {
            return 0;
        }
        match self
            .slot1_dci3_dequeue
            .checked_sub(self.slot1_dci3_ring_base)
        {
            Some(bytes) if bytes % TRB_SIZE == 0 => bytes / TRB_SIZE,
            _ => 0,
        }
    }
}
