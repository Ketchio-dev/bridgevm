//! Admin command dispatch and the admin commands that own no other module (AER, Security Send/Receive).

use super::*;
use crate::fwcfg::GuestMemoryMut;

/// Maximum outstanding Asynchronous Event Request commands retained without
/// completion. The identify controller AERL field advertises this as zero-based.
pub const MAX_ASYNC_EVENT_REQUESTS: u8 = 4;

impl NvmeController {
    /// Execute an admin command, returning the NVMe status field to report.
    pub(crate) fn execute_admin(
        &mut self,
        cmd: &SubmissionEntry,
        mem: &mut dyn GuestMemoryMut,
    ) -> CommandResult {
        let status = match cmd.opcode {
            ADMIN_OP_IDENTIFY => self.admin_identify(cmd, mem),
            ADMIN_OP_GET_LOG_PAGE => self.admin_get_log_page(cmd, mem),
            ADMIN_OP_CREATE_IO_CQ => self.admin_create_io_cq(cmd),
            ADMIN_OP_CREATE_IO_SQ => self.admin_create_io_sq(cmd),
            ADMIN_OP_SET_FEATURES => self.admin_set_features(cmd),
            ADMIN_OP_GET_FEATURES => self.admin_get_features(cmd, mem),
            ADMIN_OP_ASYNC_EVENT_REQUEST => return self.admin_async_event_request(cmd),
            // No security protocol takes data.
            ADMIN_OP_SECURITY_SEND => SC_INVALID_FIELD_DNR,
            ADMIN_OP_SECURITY_RECV => self.admin_security_receive(cmd, mem),
            ADMIN_OP_DELETE_IO_SQ | ADMIN_OP_DELETE_IO_CQ => self.admin_delete_io_queue(cmd),
            _ => SC_INVALID_OPCODE,
        };
        CommandResult::complete(status)
    }

    pub(crate) fn admin_async_event_request(&mut self, cmd: &SubmissionEntry) -> CommandResult {
        if self.async_event_requests.len() >= usize::from(MAX_ASYNC_EVENT_REQUESTS) {
            return CommandResult::complete(SC_INVALID_FIELD);
        }
        self.async_event_requests.push(cmd.command_id);
        CommandResult::pending()
    }

    /// SECURITY RECEIVE. SECP=0/SPSP=0 returns the supported-protocol list,
    /// which holds only itself.
    fn admin_security_receive(
        &mut self,
        cmd: &SubmissionEntry,
        mem: &mut dyn GuestMemoryMut,
    ) -> u16 {
        // CDW10: SECP in bits 31:24, SPSP in 23:8. The list has a 2-byte
        // length at 6, then one byte per protocol, zero-terminated.
        let list = [0, 0, 0, 0, 0, 0, 0, 2, 0, 0];
        if cmd.cdw10 >> 8 != 0 || cmd.cdw11 < list.len() as u32 {
            return SC_INVALID_FIELD_DNR;
        }
        self.write_admin_data(cmd, &list, mem)
    }

    pub(crate) fn write_admin_data(
        &mut self,
        cmd: &SubmissionEntry,
        data: &[u8],
        mem: &mut dyn GuestMemoryMut,
    ) -> u16 {
        let Some(segments) = self.guest_segments(cmd, data.len(), mem) else {
            return SC_INVALID_FIELD;
        };
        let mut rest = data;
        let written = segments.iter().all(|&(gpa, len)| {
            let (now, later) = rest.split_at(len);
            rest = later;
            mem.write_bytes(gpa, now)
        });
        self.io_segments_scratch = segments;
        if written {
            SC_SUCCESS
        } else {
            SC_INVALID_FIELD
        }
    }
}
