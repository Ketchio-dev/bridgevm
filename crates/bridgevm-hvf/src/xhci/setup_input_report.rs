use super::{trace, XhciController};

#[cfg(test)]
#[path = "setup_input_report/hold_tests.rs"]
mod hold_tests;
#[path = "setup_input_report/kind.rs"]
mod kind;

use kind::SetupInputReportKind;

pub(super) const HID_BOOT_KEYBOARD_REPORT_LEN: u32 = 8;
pub(super) const HID_BOOT_KEYBOARD_NO_KEY_REPORT: [u8; 8] = [0; 8];
const MAX_SETUP_INPUT_ACTIONS: usize = 32;
const MAX_SETUP_INPUT_REPORTS: usize = MAX_SETUP_INPUT_ACTIONS * 2;
/// Keys held down between a `down` and its `up` (`queue_setup_input_hold`): the six key slots of a
/// boot-keyboard report.
const MAX_HELD_SETUP_INPUT_KEYS: usize = 6;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SetupInputAction {
    Tab,
    Enter,
    Space,
    Key {
        name: &'static str,
        modifier: u8,
        usage: u8,
    },
}

impl SetupInputAction {
    pub const fn name(self) -> &'static str {
        match self {
            Self::Tab => "tab",
            Self::Enter => "enter",
            Self::Space => "space",
            Self::Key { name, .. } => name,
        }
    }

    pub const fn usage(self) -> u8 {
        match self {
            Self::Tab => 0x2b,
            Self::Enter => 0x28,
            Self::Space => 0x2c,
            Self::Key { usage, .. } => usage,
        }
    }

    const fn modifier(self) -> u8 {
        match self {
            Self::Key { modifier, .. } => modifier,
            Self::Tab | Self::Enter | Self::Space => 0,
        }
    }

    const fn key_report(self) -> [u8; 8] {
        [self.modifier(), 0, self.usage(), 0, 0, 0, 0, 0]
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum XhciSetupInputQueueError {
    EmptySequence,
    TooManyActions { requested: usize, max: usize },
    Busy,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct XhciSetupInputReportStats {
    pub controller_reset_generation: u64,
    pub queued_actions: u64,
    pub queued_reports: u64,
    pub emitted_key_reports: u64,
    pub emitted_release_reports: u64,
    pub empty_sequence_rejections: u64,
    pub too_many_action_rejections: u64,
    pub busy_rejections: u64,
}

/// One queued report; its bytes are fixed when it is queued, with the keys held at that point.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct SetupInputReport {
    action: SetupInputAction,
    kind: SetupInputReportKind,
    report: [u8; 8],
}

impl SetupInputReport {
    const EMPTY: Self = Self {
        action: SetupInputAction::Space,
        kind: SetupInputReportKind::Release,
        report: HID_BOOT_KEYBOARD_NO_KEY_REPORT,
    };

    pub(super) const fn bytes(self) -> [u8; 8] {
        self.report
    }
}

#[derive(Debug, Clone)]
pub(super) struct BootKeyboardReportQueue {
    reports: [SetupInputReport; MAX_SETUP_INPUT_REPORTS],
    head: usize,
    len: usize,
    /// Held keys as (modifier, usage), in press order. Every report carries them until their `up`,
    /// so Windows sees one continuous press and repeats it itself (kbdhid's typematic).
    held: [(u8, u8); MAX_HELD_SETUP_INPUT_KEYS],
    held_len: usize,
}

impl Default for BootKeyboardReportQueue {
    fn default() -> Self {
        Self {
            reports: [SetupInputReport::EMPTY; MAX_SETUP_INPUT_REPORTS],
            head: 0,
            len: 0,
            held: [(0, 0); MAX_HELD_SETUP_INPUT_KEYS],
            held_len: 0,
        }
    }
}

impl BootKeyboardReportQueue {
    fn is_empty(&self) -> bool {
        self.len == 0
    }

    pub(super) fn peek(&self) -> Option<SetupInputReport> {
        (!self.is_empty()).then_some(self.reports[self.head])
    }

    pub(super) fn pop_front(&mut self) {
        if self.len == 0 {
            return;
        }
        self.head = (self.head + 1) % self.reports.len();
        self.len -= 1;
        if self.len == 0 {
            self.head = 0;
        }
    }

    /// A controller reset: the guest re-enumerates the keyboard, so nothing stays held either.
    pub(super) fn clear(&mut self) {
        self.head = 0;
        self.len = 0;
        self.held_len = 0;
    }

    /// The held keys' report, plus `extra` (a tap's modifier and usage) when given. A tap with every
    /// slot held takes the last one for its own key report.
    fn held_report(&self, extra: Option<(u8, u8)>) -> [u8; 8] {
        let mut report = HID_BOOT_KEYBOARD_NO_KEY_REPORT;
        let mut slot = 2;
        for (modifier, usage) in self.held[..self.held_len].iter().copied().chain(extra) {
            report[0] |= modifier;
            if usage == 0 || report[2..slot].contains(&usage) {
                continue;
            }
            report[slot.min(7)] = usage;
            slot = (slot + 1).min(8);
        }
        report
    }

    fn queue_actions(
        &mut self,
        actions: &[SetupInputAction],
    ) -> Result<usize, XhciSetupInputQueueError> {
        if actions.is_empty() {
            return Err(XhciSetupInputQueueError::EmptySequence);
        }
        if actions.len() > MAX_SETUP_INPUT_ACTIONS {
            return Err(XhciSetupInputQueueError::TooManyActions {
                requested: actions.len(),
                max: MAX_SETUP_INPUT_ACTIONS,
            });
        }
        if !self.is_empty() {
            return Err(XhciSetupInputQueueError::Busy);
        }
        let release = self.held_report(None);
        for action in actions {
            self.push_back(SetupInputReport {
                action: *action,
                kind: SetupInputReportKind::Key,
                report: self.held_report(Some((action.modifier(), action.usage()))),
            });
            self.push_back(SetupInputReport {
                action: *action,
                kind: SetupInputReportKind::Release,
                report: release,
            });
        }
        Ok(actions.len() * 2)
    }

    /// Presses (`down`) or releases one key and queues the one report that changes. A key already
    /// down, or released while not down, changes nothing and queues none.
    fn queue_hold(
        &mut self,
        action: SetupInputAction,
        down: bool,
    ) -> Result<usize, XhciSetupInputQueueError> {
        if !self.is_empty() {
            return Err(XhciSetupInputQueueError::Busy);
        }
        let key = (action.modifier(), action.usage());
        let index = self.held[..self.held_len]
            .iter()
            .position(|held| *held == key);
        match (down, index) {
            (true, Some(_)) | (false, None) => return Ok(0),
            (true, None) => {
                if self.held_len == MAX_HELD_SETUP_INPUT_KEYS {
                    return Err(XhciSetupInputQueueError::TooManyActions {
                        requested: self.held_len + 1,
                        max: MAX_HELD_SETUP_INPUT_KEYS,
                    });
                }
                self.held[self.held_len] = key;
                self.held_len += 1;
            }
            (false, Some(index)) => {
                self.held.copy_within(index + 1..self.held_len, index);
                self.held_len -= 1;
            }
        }
        let kind = if down {
            SetupInputReportKind::Key
        } else {
            SetupInputReportKind::Release
        };
        self.push_back(SetupInputReport {
            action,
            kind,
            report: self.held_report(None),
        });
        Ok(1)
    }

    fn push_back(&mut self, report: SetupInputReport) {
        let index = (self.head + self.len) % self.reports.len();
        self.reports[index] = report;
        self.len += 1;
    }
}

impl XhciController {
    pub fn queue_boot_keyboard_space(&mut self) -> bool {
        self.queue_setup_input_actions(&[SetupInputAction::Space])
            .is_ok()
    }

    pub fn queue_setup_input_actions(
        &mut self,
        actions: &[SetupInputAction],
    ) -> Result<(), XhciSetupInputQueueError> {
        match self.boot_keyboard_report_queue.queue_actions(actions) {
            Ok(queued_reports) => {
                self.arm_two_entry_dci3_queue_rearm_if_consumed();
                self.setup_input_report_stats.queued_actions = self
                    .setup_input_report_stats
                    .queued_actions
                    .saturating_add(actions.len() as u64);
                self.setup_input_report_stats.queued_reports = self
                    .setup_input_report_stats
                    .queued_reports
                    .saturating_add(queued_reports as u64);
                for action in actions {
                    trace::setup_input_action_queued(
                        action.name(),
                        action.usage(),
                        action.key_report(),
                        HID_BOOT_KEYBOARD_NO_KEY_REPORT,
                        self.setup_input_report_stats.queued_actions,
                        self.setup_input_report_stats.queued_reports,
                    );
                }
                Ok(())
            }
            Err(error) => {
                self.record_setup_input_queue_rejection(error);
                Err(error)
            }
        }
    }

    /// `KEY down:<key>` / `KEY up:<key>`: holds one key in every later report until its release.
    /// Busy while earlier reports wait, like `queue_setup_input_actions`.
    pub fn queue_setup_input_hold(
        &mut self,
        action: SetupInputAction,
        down: bool,
    ) -> Result<(), XhciSetupInputQueueError> {
        match self.boot_keyboard_report_queue.queue_hold(action, down) {
            Ok(queued_reports) => {
                if queued_reports > 0 {
                    self.arm_two_entry_dci3_queue_rearm_if_consumed();
                }
                let stats = &mut self.setup_input_report_stats;
                stats.queued_actions = stats.queued_actions.saturating_add(1);
                stats.queued_reports = stats.queued_reports.saturating_add(queued_reports as u64);
                Ok(())
            }
            Err(error) => {
                self.record_setup_input_queue_rejection(error);
                Err(error)
            }
        }
    }

    pub fn setup_input_report_stats(&self) -> XhciSetupInputReportStats {
        self.setup_input_report_stats
    }

    pub(crate) fn pending_keyboard_reports(&self) -> usize {
        self.boot_keyboard_report_queue.len
    }

    pub(super) fn has_queued_setup_input_report(&self) -> bool {
        !self.boot_keyboard_report_queue.is_empty()
    }

    pub(super) fn record_setup_input_report_emitted(
        &mut self,
        queued_report: SetupInputReport,
        report: [u8; 8],
        trb_gpa: u64,
        buffer_gpa: u64,
    ) {
        match queued_report.kind {
            SetupInputReportKind::Key => {
                self.setup_input_report_stats.emitted_key_reports = self
                    .setup_input_report_stats
                    .emitted_key_reports
                    .saturating_add(1);
            }
            SetupInputReportKind::Release => {
                self.setup_input_report_stats.emitted_release_reports = self
                    .setup_input_report_stats
                    .emitted_release_reports
                    .saturating_add(1);
            }
        }
        trace::setup_input_report_emitted(trace::SetupInputReportEmittedTrace {
            action: queued_report.action.name(),
            usage: queued_report.action.usage(),
            report_kind: queued_report.kind.name(),
            report,
            dci3_trb_gpa: trb_gpa,
            buffer_gpa,
            emitted_key_reports: self.setup_input_report_stats.emitted_key_reports,
            emitted_release_reports: self.setup_input_report_stats.emitted_release_reports,
        });
    }

    fn record_setup_input_queue_rejection(&mut self, error: XhciSetupInputQueueError) {
        match error {
            XhciSetupInputQueueError::EmptySequence => {
                self.setup_input_report_stats.empty_sequence_rejections = self
                    .setup_input_report_stats
                    .empty_sequence_rejections
                    .saturating_add(1);
            }
            XhciSetupInputQueueError::TooManyActions { .. } => {
                self.setup_input_report_stats.too_many_action_rejections = self
                    .setup_input_report_stats
                    .too_many_action_rejections
                    .saturating_add(1);
            }
            XhciSetupInputQueueError::Busy => {
                self.setup_input_report_stats.busy_rejections = self
                    .setup_input_report_stats
                    .busy_rejections
                    .saturating_add(1);
            }
        }
    }
}
