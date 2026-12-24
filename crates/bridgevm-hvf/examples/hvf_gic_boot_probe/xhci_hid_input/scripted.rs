//! Keys scripted for a boot (`BRIDGEVM_XHCI_SETUP_INPUT_*`), sent once the
//! guest's serial log shows a marker. scripts/linux/fedora-smoke.sh uses it.

use std::time::{Duration, Instant};

use bridgevm_hvf::fwcfg::GuestMemoryMut;
use bridgevm_hvf::platform_virt::VirtPlatform;
use bridgevm_hvf::xhci::SetupInputAction;

use super::parse_setup_input_actions;
use crate::IncrementalSerialScan;

/// The endpoint's report counts, and how often the guest reset the controller,
/// which drops the reports still queued.
#[derive(Debug, Clone, Copy)]
struct Progress {
    queued: u64,
    sent: u64,
    controller: u64,
}

impl Progress {
    fn of(platform: &VirtPlatform) -> Self {
        let stats = platform.xhci_setup_input_report_stats();
        Self {
            queued: stats.queued_reports,
            sent: stats.emitted_key_reports + stats.emitted_release_reports,
            controller: stats.controller_reset_generation,
        }
    }
}

pub(crate) struct ScriptedInput {
    actions: Vec<SetupInputAction>,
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
    /// This boot's scripted keys. A bad script is reported and left out.
    pub(crate) fn from_env() -> Option<Self> {
        let var = |suffix: &str| std::env::var(format!("BRIDGEVM_XHCI_SETUP_INPUT_{suffix}")).ok();
        Self::parse(
            &var("ACTIONS")?,
            var("SERIAL_MARKER").as_deref(),
            var("FIRE_DELAY_MS").as_deref(),
            var("RAMFB_DELAY_MS").as_deref(),
        )
        .map_err(|error| println!("xHCI setup-input rejected: parse_error={error}"))
        .ok()
    }

    pub(super) fn parse(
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
            actions: parse_setup_input_actions(actions)?,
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
        let fired_at = self.fired_at?;
        self.captures.retain(|&delay| {
            let due = now >= fired_at + delay;
            if due {
                labels.push(format!("setup-input-delay-{}ms", delay.as_millis()));
            }
            !due
        });
        self.captures.iter().min().map(|&delay| fired_at + delay)
    }

    /// When to queue the actions, once the marker is seen. Queued actions are
    /// queued again only if a controller reset dropped every one of them.
    fn due_at(&mut self, platform: &VirtPlatform, now: Instant) -> Option<Instant> {
        let controller = Progress::of(platform).controller;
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
        let before = Progress::of(platform);
        let idle = before.queued == before.sent;
        // input.ctl's keys are still going out; a reset's losses are not.
        if !idle && self.attempt.is_none() {
            return;
        }
        self.attempt = Some(before);
        platform.set_host_now(now); // Pace from now, not from the last exit.
        if let Err(error) = platform.queue_xhci_setup_input_actions_with_mem(&self.actions, mem) {
            println!("xHCI setup-input injection setup-input rejected: queue_error={error:?}");
            return;
        }
        if idle {
            labels.push("setup-input-before".into());
        }
        self.note_sent(platform, now);
    }

    fn note_sent(&mut self, platform: &VirtPlatform, now: Instant) {
        let sent = Progress::of(platform).sent;
        if self.attempt.is_some_and(|attempt| sent > attempt.sent) {
            self.fired_at = Some(now);
            // scripts/linux/fedora-devices.py waits for this line.
            println!(
                "xHCI setup-input injection setup-input fired: actions={:?}",
                self.actions
            );
        }
    }

    pub(crate) fn print_summary(&self) {
        println!(
            "xHCI setup-input injection setup-input: fired={} attempted={} marker_seen={}",
            self.fired_at.is_some(),
            self.attempt.is_some(),
            self.scan.found
        );
    }
}
