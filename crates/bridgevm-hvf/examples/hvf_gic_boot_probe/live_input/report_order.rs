//! Control-file order across the keyboard and pointer endpoints, which queue
//! and pace their reports separately.

use bridgevm_hvf::platform_virt::VirtPlatform;
use std::time::{Duration, Instant};

/// An endpoint that sends nothing for this long is one the guest does not read
/// (firmware, no driver yet), and must not hold up the other.
const UNREAD_AFTER: Duration = Duration::from_millis(500);
/// The same for an endpoint whose driver has taken a report: a guest under load
/// can be slow to come back for the next one, and a click must not overtake the
/// text before it. Linux stops polling a device nobody has open without
/// stopping the other, so this wait ends too.
const DRIVER_GONE_AFTER: Duration = Duration::from_secs(5);

#[derive(Default)]
struct Endpoint {
    sent: u64,
    /// A driver has taken a report since the endpoint was last started.
    driven: bool,
    /// When a report last left, or none was waiting.
    since: Option<Instant>,
    waiting: bool,
    unread: bool,
}

impl Endpoint {
    fn observe(&mut self, pending: bool, sent: u64, running: bool, now: Instant) {
        self.driven = running && (self.driven || sent != self.sent);
        if !pending || sent != self.sent || self.since.is_none() {
            self.sent = sent;
            self.since = Some(now);
        }
        let limit = if self.driven { DRIVER_GONE_AFTER } else { UNREAD_AFTER };
        self.unread = pending
            && self
                .since
                .is_some_and(|since| now.saturating_duration_since(since) >= limit);
        self.waiting = pending && !self.unread;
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
        let [keyboard, pointer] = platform.xhci_hid_endpoints_running();
        let keys = platform.xhci_setup_input_report_stats();
        self.keyboard.observe(
            platform.pending_keyboard_reports() != 0,
            keys.emitted_key_reports + keys.emitted_release_reports,
            keyboard,
            now,
        );
        self.pointer.observe(
            platform.has_pending_pointer_reports(),
            platform.xhci_pointer_input_report_stats().emitted_reports(),
            pointer,
            now,
        );
    }

    pub(super) fn keyboard_waiting(&self) -> bool {
        self.keyboard.waiting
    }

    /// Whether an endpoint has reports the guest does not take.
    pub(super) fn unread(&self) -> bool {
        self.keyboard.unread || self.pointer.unread
    }

    pub(super) fn pointer_waiting(&self) -> bool {
        self.pointer.waiting
    }
}
