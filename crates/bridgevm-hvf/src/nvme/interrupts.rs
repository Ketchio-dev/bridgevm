//! MSI-X completion events, vector raise/drain.

use super::*;
use crate::msix::MsixMessage;

/// Completion metadata that the platform layer turns into an interrupt.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct NvmeCompletionEvent {
    pub cqid: u16,
    pub vector: u16,
}

impl NvmeController {
    pub fn raise_msix(
        &mut self,
        vector: u16,
        function_enabled: bool,
        function_masked: bool,
    ) -> Option<MsixMessage> {
        self.msix.raise(vector, function_enabled, function_masked)
    }

    pub fn drain_pending_msix(
        &mut self,
        function_enabled: bool,
        function_masked: bool,
    ) -> Vec<MsixMessage> {
        self.msix.drain_pending(function_enabled, function_masked)
    }

    pub fn drain_pending_msix_into(
        &mut self,
        function_enabled: bool,
        function_masked: bool,
        out: &mut Vec<MsixMessage>,
    ) {
        self.msix
            .drain_pending_into(function_enabled, function_masked, out);
    }
}
