use std::collections::VecDeque;

use super::{trace::xhci_trace, XhciController};

pub(super) const HID_BOOT_KEYBOARD_REPORT_LEN: u32 = 8;
pub(super) const HID_BOOT_KEYBOARD_NO_KEY_REPORT: [u8; 8] = [0; 8];
const MAX_SETUP_INPUT_ACTIONS: usize = 32;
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
    /// A typed character. Its reports may follow each other faster than a
    /// key's (`VirtPlatform::set_xhci_text_report_interval`).
    Text {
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
            Self::Key { name, .. } | Self::Text { name, .. } => name,
        }
    }

    pub const fn usage(self) -> u8 {
        match self {
            Self::Tab => 0x2b,
            Self::Enter => 0x28,
            Self::Space => 0x2c,
            Self::Key { usage, .. } | Self::Text { usage, .. } => usage,
        }
    }

    const fn modifier(self) -> u8 {
        match self {
            Self::Key { modifier, .. } | Self::Text { modifier, .. } => modifier,
            Self::Tab | Self::Enter | Self::Space => 0,
        }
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

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum SetupInputReportKind {
    Key,
    Release,
}

/// One queued report; its bytes are fixed when it is queued, with the keys held at that point.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct SetupInputReport {
    kind: SetupInputReportKind,
    report: [u8; 8],
    text: bool,
}

impl SetupInputReport {
    pub(super) const fn bytes(self) -> [u8; 8] {
        self.report
    }
}

#[derive(Debug, Clone, Default)]
pub(super) struct BootKeyboardReportQueue {
    reports: VecDeque<SetupInputReport>,
    /// Held keys as (modifier, usage), in press order. Every report carries them until their `up`,
    /// so Windows sees one continuous press and repeats it itself (kbdhid's typematic).
    held: Vec<(u8, u8)>,
}

impl BootKeyboardReportQueue {
    pub(super) fn peek(&self) -> Option<SetupInputReport> {
        self.reports.front().copied()
    }

    pub(super) fn pop_front(&mut self) {
        self.reports.pop_front();
    }

    pub(super) fn unread(&self) -> impl Iterator<Item = [u8; 8]> + '_ {
        self.reports.iter().map(|report| report.bytes())
    }

    /// A controller reset: the guest re-enumerates the keyboard, so nothing stays held either.
    pub(super) fn clear(&mut self) {
        self.reports.clear();
        self.held.clear();
    }

    /// The held keys' report, plus `extra` (a tap's modifier and usage) when given. A tap with every
    /// slot held takes the last one for its own key report.
    pub(super) fn held_report(&self, extra: Option<(u8, u8)>) -> [u8; 8] {
        let mut report = HID_BOOT_KEYBOARD_NO_KEY_REPORT;
        let mut slot = 2;
        for (modifier, usage) in self.held.iter().copied().chain(extra) {
            report[0] |= modifier;
            if usage == 0 || report[2..slot].contains(&usage) {
                continue;
            }
            report[slot.min(7)] = usage;
            slot = (slot + 1).min(8);
        }
        report
    }

    pub(super) fn queue_actions(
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
        if !self.reports.is_empty() {
            return Err(XhciSetupInputQueueError::Busy);
        }
        let release = self.held_report(None);
        for action in actions {
            let text = matches!(action, SetupInputAction::Text { .. });
            self.reports.push_back(SetupInputReport {
                kind: SetupInputReportKind::Key,
                report: self.held_report(Some((action.modifier(), action.usage()))),
                text,
            });
            self.reports.push_back(SetupInputReport {
                kind: SetupInputReportKind::Release,
                report: release,
                text,
            });
        }
        Ok(actions.len() * 2)
    }

    /// Presses (`down`) or releases one key and queues the one report that changes. A key already
    /// down, or released while not down, changes nothing and queues none.
    pub(super) fn queue_hold(
        &mut self,
        action: SetupInputAction,
        down: bool,
    ) -> Result<usize, XhciSetupInputQueueError> {
        if !self.reports.is_empty() {
            return Err(XhciSetupInputQueueError::Busy);
        }
        let key = (action.modifier(), action.usage());
        let index = self.held.iter().position(|held| *held == key);
        match (down, index) {
            (true, Some(_)) | (false, None) => return Ok(0),
            (true, None) => {
                if self.held.len() == MAX_HELD_SETUP_INPUT_KEYS {
                    return Err(XhciSetupInputQueueError::TooManyActions {
                        requested: self.held.len() + 1,
                        max: MAX_HELD_SETUP_INPUT_KEYS,
                    });
                }
                self.held.push(key);
            }
            (false, Some(index)) => {
                self.held.remove(index);
            }
        }
        let kind = if down {
            SetupInputReportKind::Key
        } else {
            SetupInputReportKind::Release
        };
        self.reports.push_back(SetupInputReport {
            kind,
            report: self.held_report(None),
            text: false,
        });
        Ok(1)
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
                self.setup_input_report_stats.queued_actions += actions.len() as u64;
                self.setup_input_report_stats.queued_reports += queued_reports as u64;
                xhci_trace!("setup input queued {actions:?}");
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
                let stats = &mut self.setup_input_report_stats;
                stats.queued_actions += 1;
                stats.queued_reports += queued_reports as u64;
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
        self.boot_keyboard_report_queue.reports.len()
    }

    /// Whether the next keyboard report is part of a typed character.
    pub(crate) fn next_keyboard_report_is_text(&self) -> bool {
        self.boot_keyboard_report_queue
            .peek()
            .is_some_and(|report| report.text)
    }

    pub(super) fn has_queued_setup_input_report(&self) -> bool {
        !self.boot_keyboard_report_queue.reports.is_empty()
    }

    pub(super) fn record_setup_input_report_emitted(&mut self, report: SetupInputReport) {
        match report.kind {
            SetupInputReportKind::Key => self.setup_input_report_stats.emitted_key_reports += 1,
            SetupInputReportKind::Release => {
                self.setup_input_report_stats.emitted_release_reports += 1;
            }
        }
        xhci_trace!("setup input emitted {report:x?}");
    }

    fn record_setup_input_queue_rejection(&mut self, error: XhciSetupInputQueueError) {
        let stats = &mut self.setup_input_report_stats;
        match error {
            XhciSetupInputQueueError::EmptySequence => stats.empty_sequence_rejections += 1,
            XhciSetupInputQueueError::TooManyActions { .. } => {
                stats.too_many_action_rejections += 1
            }
            XhciSetupInputQueueError::Busy => stats.busy_rejections += 1,
        }
    }
}
