//! The recent commands kept for the guest watchdog's report.

use super::*;
/// Number of recent commands retained for live bring-up diagnostics.
pub const COMMAND_TRACE_CAPACITY: usize = 256;

/// Completion routing metadata captured with a processed NVMe command.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct NvmeCompletionTrace {
    pub cqid: u16,
    pub vector: u16,
}

/// A recent NVMe submission entry processed by the controller.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct NvmeCommandTrace {
    pub sqid: u16,
    pub cqid: u16,
    pub sq_head: u16,
    pub sq_tail: u16,
    pub sq_entry_gpa: u64,
    pub opcode: u8,
    pub command_id: u16,
    pub nsid: u32,
    pub prp1: u64,
    pub prp2: u64,
    pub cdw10: u32,
    pub cdw11: u32,
    pub cdw12: u32,
    pub cdw13: u32,
    pub cdw14: u32,
    pub cdw15: u32,
    pub status: u16,
    pub completion_posted: bool,
    pub completion: Option<NvmeCompletionTrace>,
}

impl NvmeCommandTrace {
    pub(crate) fn new(
        (sqid, cqid): (u16, u16),
        cmd: &SubmissionEntry,
        status: u16,
        completion_posted: bool,
        completion: Option<NvmeCompletionEvent>,
    ) -> Self {
        Self {
            sqid,
            cqid,
            sq_head: 0,
            sq_tail: 0,
            sq_entry_gpa: 0,
            opcode: cmd.opcode,
            command_id: cmd.command_id,
            nsid: cmd.nsid,
            prp1: cmd.prp1,
            prp2: cmd.prp2,
            cdw10: cmd.cdw10,
            cdw11: cmd.cdw11,
            cdw12: cmd.cdw12,
            cdw13: cmd.cdw13,
            cdw14: cmd.cdw14,
            cdw15: cmd.cdw15,
            status,
            completion_posted,
            completion: completion.map(|c| NvmeCompletionTrace {
                cqid: c.cqid,
                vector: c.vector,
            }),
        }
    }
}

impl NvmeController {
    /// Snapshot recent commands processed by the queue engine, oldest first.
    pub fn recent_command_trace(&self) -> Vec<NvmeCommandTrace> {
        self.command_trace.iter().copied().collect()
    }

    pub(crate) fn record_command_trace(&mut self, trace: NvmeCommandTrace) {
        if self.command_trace.len() == COMMAND_TRACE_CAPACITY {
            self.command_trace.pop_front();
        }
        self.command_trace.push_back(trace);
    }
}
