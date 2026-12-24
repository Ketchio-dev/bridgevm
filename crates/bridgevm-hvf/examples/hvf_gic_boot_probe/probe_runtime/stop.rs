//! Why a boot ended, and what the process does about it.

use crate::reboot_watchdog::RESET_EXIT_CODE;
use crate::{PsciTerminalAction, PSCI_SYSTEM_OFF, PSCI_SYSTEM_RESET};
use std::process::ExitCode;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum StopKind {
    /// The host ended it: a request, a limit or a serial line it looked for.
    Host,
    /// The guest's SYSTEM_OFF.
    PowerOff,
    /// The guest's SYSTEM_RESET or the app's Reset.
    Reset,
    /// A reset the runtime answers with a fresh process.
    Recreate,
    /// The VM cannot go on.
    Failed,
}

impl StopKind {
    pub(crate) fn exit_code(self) -> ExitCode {
        match self {
            Self::Failed => ExitCode::FAILURE,
            Self::Recreate => ExitCode::from(RESET_EXIT_CODE),
            Self::Host | Self::PowerOff | Self::Reset => ExitCode::SUCCESS,
        }
    }
}

#[derive(Debug, Eq, PartialEq)]
pub(crate) struct Stop {
    pub(crate) kind: StopKind,
    /// What the final report's `stop: ` line says.
    pub(crate) reason: String,
}

impl Stop {
    pub(crate) fn new(kind: StopKind, reason: impl Into<String>) -> Self {
        let reason = reason.into();
        Self { kind, reason }
    }

    pub(crate) fn failed(reason: impl Into<String>) -> Self {
        Self::new(StopKind::Failed, reason)
    }

    /// A terminal PSCI call, from any vCPU.
    pub(crate) fn guest(action: PsciTerminalAction) -> Self {
        let (kind, id, what) = match action {
            PsciTerminalAction::SystemOff => (StopKind::PowerOff, PSCI_SYSTEM_OFF, "system off"),
            PsciTerminalAction::SystemReset => (StopKind::Reset, PSCI_SYSTEM_RESET, "system reset"),
        };
        Self::new(kind, format!("PSCI {id:#x} ({what})"))
    }

    /// The stop once every secondary has ended: one that failed, even after
    /// vCPU0 took a reset, makes the run a failure, which never reboots.
    pub(crate) fn after_secondaries(self, secondary_failed: bool) -> Self {
        if secondary_failed && self.kind != StopKind::Failed {
            return Self::failed("secondary vCPU fatal run error");
        }
        self
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_reset_whose_secondary_failed_ends_the_run_as_a_failure() {
        let reset = || Stop::guest(PsciTerminalAction::SystemReset);
        assert_eq!(reset().after_secondaries(false), reset());
        let failed = reset().after_secondaries(true);
        assert_eq!(failed.kind, StopKind::Failed);
        assert_eq!(failed.kind.exit_code(), ExitCode::FAILURE);
        // vCPU0's own failure keeps its reason.
        let own = Stop::failed("hv_vcpu_run error 0x1").after_secondaries(true);
        assert_eq!(own.reason, "hv_vcpu_run error 0x1");
    }
}
