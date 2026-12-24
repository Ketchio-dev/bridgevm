//! Input scripted for a boot (`BRIDGEVM_XHCI_*_INPUT*`): keys or a pointer
//! sequence, sent once the guest's serial log shows a marker.

use std::time::{Duration, Instant};

use bridgevm_hvf::fwcfg::GuestMemoryMut;
use bridgevm_hvf::platform_virt::VirtPlatform;
use bridgevm_hvf::xhci::{PointerInputAction, SetupInputAction};

use super::{parse_pointer_input_actions, parse_setup_input_actions};
use crate::IncrementalSerialScan;

#[derive(Debug)]
enum Actions {
    Keys(Vec<SetupInputAction>),
    Pointer(Vec<PointerInputAction>),
}

impl Actions {
    fn kind(&self) -> &'static str {
        match self {
            Self::Keys(_) => "setup-input",
            Self::Pointer(_) => "pointer-input",
        }
    }

    fn progress(&self, platform: &VirtPlatform) -> Progress {
        match self {
            Self::Keys(_) => {
                let stats = platform.xhci_setup_input_report_stats();
                Progress {
                    queued: stats.queued_reports,
                    sent: stats.emitted_key_reports + stats.emitted_release_reports,
                    controller: stats.controller_reset_generation,
                }
            }
            Self::Pointer(_) => {
                let stats = platform.xhci_pointer_input_report_stats();
                Progress {
                    queued: stats.queued_reports,
                    sent: stats.emitted_reports(),
                    controller: stats.controller_reset_generation,
                }
            }
        }
    }
}

/// The endpoint's report counts, and how often the guest reset the controller,
/// which drops the reports still queued.
#[derive(Debug, Clone, Copy)]
struct Progress {
    queued: u64,
    sent: u64,
    controller: u64,
}

pub(crate) struct ScriptedInput {
    name: &'static str,
    actions: Actions,
    marker: Vec<u8>,
    scan: IncrementalSerialScan,
    marker_seen_at: Option<Instant>,
    delay: Duration,
    /// Frames to capture this long after the input was sent.
    captures: Vec<Duration>,
    /// Progress just before the last attempt to queue the actions.
    attempt: Option<Progress>,
    /// When the first report reached the guest: never sent again.
    fired_at: Option<Instant>,
}

impl ScriptedInput {
    /// This boot's scripted input. A bad one is reported and left out.
    pub(crate) fn all_from_env() -> Vec<Self> {
        [
            ("setup-input", "BRIDGEVM_XHCI_SETUP_INPUT"),
            ("setup-input-2", "BRIDGEVM_XHCI_SETUP_INPUT2"),
            ("setup-input-3", "BRIDGEVM_XHCI_SETUP_INPUT3"),
            ("pointer-input", "BRIDGEVM_XHCI_POINTER_INPUT"),
        ]
        .into_iter()
        .filter_map(|(name, prefix)| {
            let var = |suffix: &str| std::env::var(format!("{prefix}_{suffix}")).ok();
            let parsed = Self::parse(
                name,
                &var("ACTIONS")?,
                var("SERIAL_MARKER").as_deref(),
                var("FIRE_DELAY_MS").as_deref(),
                var("RAMFB_DELAY_MS").as_deref(),
            );
            parsed
                .map_err(|error| println!("xHCI {name} rejected: parse_error={error}"))
                .ok()
        })
        .collect()
    }

    pub(super) fn parse(
        name: &'static str,
        actions: &str,
        marker: Option<&str>,
        delay_ms: Option<&str>,
        captures_ms: Option<&str>,
    ) -> Result<Self, &'static str> {
        let millis = |value: &str| {
            let parsed = value.trim().parse().map(Duration::from_millis);
            parsed.map_err(|_| "delay_invalid")
        };
        Ok(Self {
            name,
            actions: if name == "pointer-input" {
                Actions::Pointer(parse_pointer_input_actions(actions, false)?)
            } else {
                Actions::Keys(parse_setup_input_actions(actions)?)
            },
            marker: marker.unwrap_or("BdsDxe: starting Boot").into(),
            scan: IncrementalSerialScan::default(),
            marker_seen_at: None,
            delay: delay_ms.map_or(Ok(Duration::ZERO), millis)?,
            captures: captures_ms
                .unwrap_or("1000,5000,15000")
                .split(',')
                .map(millis)
                .collect::<Result<_, _>>()?,
            attempt: None,
            fired_at: None,
        })
    }

    /// Send the actions when they are due, add the frames to capture now to
    /// `labels`, and return when this input next needs a pass.
    pub(crate) fn tick(
        &mut self,
        platform: &mut VirtPlatform,
        mem: &mut dyn GuestMemoryMut,
        now: Instant,
        labels: &mut Vec<String>,
    ) -> Option<Instant> {
        if self.fired_at.is_none() {
            self.note_sent(platform, now);
        }
        if self.fired_at.is_none() {
            let due = self.due_at(platform, now)?;
            if due > now {
                return Some(due);
            }
            self.send(platform, mem, now, labels);
        }
        let (kind, fired_at) = (self.actions.kind(), self.fired_at?);
        self.captures.retain(|&delay| {
            let due = now >= fired_at + delay;
            if due {
                labels.push(format!("{kind}-delay-{}ms", delay.as_millis()));
            }
            !due
        });
        self.captures.iter().min().map(|&delay| fired_at + delay)
    }

    /// When to queue the actions, once the marker is seen. Queued actions are
    /// queued again only if a controller reset dropped every one of them.
    fn due_at(&mut self, platform: &VirtPlatform, now: Instant) -> Option<Instant> {
        let controller = self.actions.progress(platform).controller;
        if self.attempt.is_some_and(|attempt| attempt.controller == controller)
            || !self.scan.contains_new(platform.uart_output(), &self.marker)
        {
            return None;
        }
        Some(*self.marker_seen_at.get_or_insert(now) + self.delay)
    }

    fn send(
        &mut self,
        platform: &mut VirtPlatform,
        mem: &mut dyn GuestMemoryMut,
        now: Instant,
        labels: &mut Vec<String>,
    ) {
        let before = self.actions.progress(platform);
        let idle = before.queued == before.sent;
        // Another script's keys are still going out; a reset's losses are not.
        if !idle && self.attempt.is_none() && matches!(self.actions, Actions::Keys(_)) {
            return;
        }
        self.attempt = Some(before);
        platform.set_host_now(now); // Pace from now, not from the last exit.
        let queued = match &self.actions {
            Actions::Keys(actions) => platform
                .queue_xhci_setup_input_actions_with_mem(actions, mem)
                .map_err(|error| format!("{error:?}")),
            Actions::Pointer(actions) => platform
                .queue_xhci_pointer_input_actions_with_mem(actions, mem)
                .map_err(|error| format!("{error:?}")),
        };
        let (kind, name) = (self.actions.kind(), self.name);
        if let Err(error) = queued {
            println!("xHCI {kind} injection {name} rejected: queue_error={error}");
            return;
        }
        if idle {
            labels.push(format!("{kind}-before"));
        }
        self.note_sent(platform, now);
    }

    fn note_sent(&mut self, platform: &VirtPlatform, now: Instant) {
        let sent = self.actions.progress(platform).sent;
        if self.attempt.is_some_and(|attempt| sent > attempt.sent) {
            self.fired_at = Some(now);
            // scripts/linux/fedora-devices.py waits for this line.
            println!(
                "xHCI {} injection {} fired: actions={:?}",
                self.actions.kind(),
                self.name,
                self.actions
            );
        }
    }

    pub(crate) fn print_summary(&self) {
        println!(
            "xHCI {} injection {}: fired={} attempted={} marker_seen={}",
            self.actions.kind(),
            self.name,
            self.fired_at.is_some(),
            self.attempt.is_some(),
            self.scan.found
        );
    }
}
