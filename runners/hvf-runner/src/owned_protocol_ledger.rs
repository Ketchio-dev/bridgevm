//! Counts the run's helpers for `complete`, and turns runtime facts into events.
use super::dto::{Child, Event, Summary, Unconfirmed};
use bridgevm_hvf_runtime::RuntimeLifecycleEvent;
use std::os::unix::process::ExitStatusExt;
const ROLE: &str = "helper";
#[derive(Default)]
pub(super) struct Ledger {
    pub helper: Summary,
}
impl Ledger {
    pub fn observe(&mut self, fact: RuntimeLifecycleEvent) -> Event {
        let (pid, generation, status) = match fact {
            RuntimeLifecycleEvent::CleanupUnconfirmed { value, generation } => {
                let mut event = Event::new("cleanupUnconfirmed");
                event.unconfirmed = Some(Unconfirmed {
                    role: ROLE.into(),
                    pid: value.pid,
                    generation,
                    reason: value.reason.into(),
                    media_lease_disposition: "retained".into(),
                });
                return event;
            }
            RuntimeLifecycleEvent::ChildStarted { pid, generation } => (pid, generation, None),
            RuntimeLifecycleEvent::ChildReaped {
                pid,
                generation,
                status,
            } => (pid, generation, Some(status)),
        };
        let mut child = Child {
            role: ROLE.into(),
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
            self.helper.reaped_count += 1;
            self.helper.last = Some(child.clone());
        } else {
            event = Event::new("childStarted");
            self.helper.spawned_count += 1;
        }
        event.child = Some(child);
        event
    }
    pub fn helper_running(&self) -> bool {
        self.helper.spawned_count > self.helper.reaped_count
    }
}
