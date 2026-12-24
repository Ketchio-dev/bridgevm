//! Control-file order across the keyboard and pointer endpoints, which queue
//! and pace their reports separately.

use bridgevm_hvf::platform_virt::VirtPlatform;
use std::time::{Duration, Instant};

/// An endpoint that sends nothing for this long is one the guest does not read
/// (firmware, no driver yet), and must not hold up the other.
const UNREAD_AFTER: Duration = Duration::from_millis(500);

#[derive(Default)]
struct Endpoint {
    sent: u64,
    /// When a report last left, or none was waiting.
    since: Option<Instant>,
    waiting: bool,
}

impl Endpoint {
    fn observe(&mut self, pending: bool, sent: u64, now: Instant) {
        if !pending || sent != self.sent || self.since.is_none() {
            self.sent = sent;
            self.since = Some(now);
        }
        self.waiting = pending
            && self
                .since
                .is_some_and(|since| now.saturating_duration_since(since) < UNREAD_AFTER);
    }
}

/// Which endpoints still have earlier reports worth waiting for.
#[derive(Default)]
pub(super) struct ReportOrder {
    keyboard: Endpoint,
    pointer: Endpoint,
}

impl ReportOrder {
    pub(super) fn observe(&mut self, platform: &VirtPlatform, now: Instant) {
        // A pause is not a guest that stopped reading.
        let now = bridgevm_hvf::vm_clock::active_at(now);
        let keys = platform.xhci_setup_input_report_stats();
        self.keyboard.observe(
            platform.pending_keyboard_reports() != 0,
            keys.emitted_key_reports + keys.emitted_release_reports,
            now,
        );
        let pointer = platform.xhci_pointer_input_report_stats();
        self.pointer.observe(
            platform.has_pending_pointer_reports(),
            pointer.emitted_move_reports
                + pointer.emitted_button_reports
                + pointer.emitted_release_reports
                + pointer.emitted_wheel_reports,
            now,
        );
    }

    pub(super) fn keyboard_waiting(&self) -> bool {
        self.keyboard.waiting
    }

    pub(super) fn pointer_waiting(&self) -> bool {
        self.pointer.waiting
    }
}
