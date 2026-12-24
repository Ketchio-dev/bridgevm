//! I/O queue creation and deletion.

use super::*;
use crate::pcie::NVME_MSIX_VECTOR_COUNT;

// NVMe 1.4 §§4.1.3, 5.3–5.4: command-specific Invalid Queue Size.
const SC_INVALID_QUEUE_SIZE: u16 = 0x0102;
const PHYSICALLY_CONTIGUOUS: u32 = CREATE_IO_CQ_PC_BIT;

pub(super) fn io_queue_size(cmd: &SubmissionEntry) -> Result<u16, u16> {
    let zero_based = (cmd.cdw10 >> 16) as u16;
    if zero_based == 0 || zero_based >= MAX_QUEUE_ENTRIES {
        return Err(SC_INVALID_QUEUE_SIZE);
    }
    // CAP.CQR is set: PRP1 must be a contiguous buffer, not a PRP list.
    if cmd.cdw11 & PHYSICALLY_CONTIGUOUS == 0 {
        return Err(SC_INVALID_FIELD);
    }
    Ok(zero_based + 1)
}

// NVMe 1.4 sections 5.5–5.6: command-specific status (SCT = 1).
pub(super) const SC_INVALID_QUEUE_IDENTIFIER: u16 = 0x0101;
const SC_INVALID_QUEUE_DELETION: u16 = 0x010c;

impl NvmeController {
    /// CREATE I/O COMPLETION QUEUE (NVMe 1.4 §5.3). CDW10: QID bits 15:0,
    /// QSIZE bits 31:16 (0-based). CDW11: PC bit 0, IEN bit 1, interrupt
    /// vector bits 31:16. PRP1 is the queue base.
    pub(crate) fn admin_create_io_cq(&mut self, cmd: &SubmissionEntry) -> u16 {
        let qid = (cmd.cdw10 & 0xffff) as usize;
        let interrupt_vector = ((cmd.cdw11 >> CREATE_IO_CQ_IV_SHIFT) & 0xffff) as u16;
        let interrupts_enabled = cmd.cdw11 & CREATE_IO_CQ_IEN_BIT != 0;
        if qid == 0 || qid > usize::from(self.max_io_queues) {
            return SC_INVALID_FIELD; // QID 0 is admin; higher QIDs lack doorbells.
        }
        let qsize = match io_queue_size(cmd) {
            Ok(size) => size,
            Err(status) => return status,
        };
        if interrupts_enabled && interrupt_vector >= NVME_MSIX_VECTOR_COUNT {
            return SC_INVALID_FIELD;
        }
        if self.cqs.get(qid).is_some_and(Option::is_some) {
            return SC_INVALID_QUEUE_IDENTIFIER;
        }
        ensure_slot(&mut self.cqs, qid);
        self.cqs[qid] = Some(CompletionQueue {
            base: cmd.prp1,
            size: qsize,
            tail: 0,
            phase: true,
            head: 0,
            interrupt_vector,
            interrupts_enabled,
        });
        SC_SUCCESS
    }

    /// CREATE I/O SUBMISSION QUEUE (NVMe 1.4 §5.4). CDW10: QID / QSIZE as for
    /// the CQ; CDW11 bits 31:16 carry the associated CQID. PRP1 is the base.
    pub(crate) fn admin_create_io_sq(&mut self, cmd: &SubmissionEntry) -> u16 {
        let qid = (cmd.cdw10 & 0xffff) as usize;
        let cqid = ((cmd.cdw11 >> 16) & 0xffff) as u16;
        if qid == 0 || qid > usize::from(self.max_io_queues) {
            return SC_INVALID_FIELD;
        }
        let qsize = match io_queue_size(cmd) {
            Ok(size) => size,
            Err(status) => return status,
        };
        // The completion queue this SQ targets must already exist.
        if self.cqs.get(cqid as usize).map(Option::is_some) != Some(true) {
            return SC_INVALID_FIELD;
        }
        if cqid == 0 || self.sqs.get(qid).is_some_and(Option::is_some) {
            return SC_INVALID_QUEUE_IDENTIFIER;
        }
        ensure_slot(&mut self.sqs, qid);
        self.sqs[qid] = Some(SubmissionQueue {
            base: cmd.prp1,
            size: qsize,
            head: 0,
            tail_doorbell: 0,
            cqid,
        });
        self.clear_sq_pending(qid);
        SC_SUCCESS
    }

    pub(crate) fn admin_delete_io_queue(&mut self, cmd: &SubmissionEntry) -> u16 {
        let qid = (cmd.cdw10 & 0xffff) as usize;
        if qid == 0 {
            return SC_INVALID_QUEUE_IDENTIFIER;
        }
        match cmd.opcode {
            ADMIN_OP_DELETE_IO_SQ => {
                if !self.sqs.get(qid).is_some_and(Option::is_some) {
                    return SC_INVALID_QUEUE_IDENTIFIER;
                }
                // Execution is synchronous. Removing unfetched work implicitly
                // aborts it before the admin delete completion is posted.
                self.sqs[qid] = None;
                self.clear_sq_pending(qid);
                self.drop_held(|sqid| usize::from(sqid) == qid);
            }
            ADMIN_OP_DELETE_IO_CQ => {
                if !self.cqs.get(qid).is_some_and(Option::is_some) {
                    return SC_INVALID_QUEUE_IDENTIFIER;
                }
                if self
                    .sqs
                    .iter()
                    .flatten()
                    .any(|sq| usize::from(sq.cqid) == qid)
                {
                    return SC_INVALID_QUEUE_DELETION;
                }
                self.cqs[qid] = None;
            }
            _ => return SC_INVALID_OPCODE,
        }
        SC_SUCCESS
    }
}
