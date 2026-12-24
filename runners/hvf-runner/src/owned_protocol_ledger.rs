//! Counts the run's children for `complete`, and turns runtime facts into events.
use super::dto::{Child, Event, Summary, Unconfirmed};
use bridgevm_hvf_runtime::{ChildRole, DirectoryDisposition, RuntimeLifecycleEvent};
use std::os::unix::process::ExitStatusExt;
#[derive(Default)]
pub(super) struct Ledger {
    pub helper: Summary,
    pub swtpm: Summary,
    pub directory: Option<DirectoryDisposition>,
}
impl Ledger {
    pub fn observe(&mut self, fact: RuntimeLifecycleEvent) -> Option<Event> {
        let (role, pid, generation, status) = match fact {
            RuntimeLifecycleEvent::SwtpmDirectory(value) => {
                self.directory = Some(value);
                return None;
            }
            RuntimeLifecycleEvent::CleanupUnconfirmed { value, generation } => {
                let mut event = Event::new("cleanupUnconfirmed");
                event.unconfirmed = Some(Unconfirmed {
                    role: role_name(value.role).into(),
                    pid: value.pid,
                    generation,
                    reason: value.reason.into(),
                    media_lease_disposition: "retained".into(),
                });
                return Some(event);
            }
            RuntimeLifecycleEvent::ChildStarted {
                role,
                pid,
                generation,
            } => (role, pid, generation, None),
            RuntimeLifecycleEvent::ChildReaped {
                role,
                pid,
                generation,
                status,
            } => (role, pid, generation, Some(status)),
        };
        let summary = match role {
            ChildRole::Helper => &mut self.helper,
            ChildRole::Swtpm => &mut self.swtpm,
        };
        let mut child = Child {
            role: role_name(role).into(),
            pid,
            generation,
            reason: None,
            status: None,
        };
        let mut event;
        if let Some(status) = status {
            event = Event::new("childReaped");
            let signal = status.signal();
            child.reason = Some(if signal.is_some() { "signal" } else { "exit" }.into());
            child.status = signal.or(status.code());
            summary.reaped_count += 1;
            summary.last = Some(child.clone());
        } else {
            event = Event::new("childStarted");
            summary.spawned_count += 1;
        }
        event.child = Some(child);
        Some(event)
    }
    pub fn helper_running(&self) -> bool {
        self.helper.spawned_count > self.helper.reaped_count
    }
    pub fn directory_name(&self) -> &'static str {
        match self.directory {
            None => "notCreated",
            Some(DirectoryDisposition::Removed) => "removed",
            _ => "removeFailed",
        }
    }
}
fn role_name(role: ChildRole) -> &'static str {
    match role {
        ChildRole::Helper => "helper",
        ChildRole::Swtpm => "swtpm",
    }
}
