//! Wake vCPU0 on live input and while a burst still needs device ticks.

use std::sync::atomic::AtomicU64;
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc,
};
use std::time::{Duration, Instant};

use crate::live_input::POLL_INTERVAL;

use bridgevm_hvf::platform_virt::VirtPlatform;

use crate::live_input::InputControlFile;
use crate::xhci_hid_input::SetupInputHostWake;
use crate::{hv_vcpus_exit, watchdog_generation_matches, HvVcpuT, EXIT_CANCELED};

#[path = "input_control_wake/vnode.rs"]
mod vnode;
#[path = "input_control_wake/followup_timer.rs"]
mod followup_timer;
use followup_timer::FollowupTimer;

pub struct InputControlWake {
    fired: Arc<AtomicBool>,
    followup: Option<Arc<FollowupTimer>>,
    retry: Retry,
}

impl InputControlWake {
    pub fn new() -> Self {
        Self {
            fired: Arc::new(AtomicBool::new(false)),
            followup: None,
            retry: Retry::default(),
        }
    }

    pub fn ensure_started(&mut self, vcpu: HvVcpuT) {
        if self.followup.is_some() {
            return;
        }
        if let Some(file) = InputControlFile::from_env() {
            let fired = Arc::clone(&self.fired);
            std::thread::spawn(move || vnode::watch(file, vcpu, fired));
        }
        self.start_followups(move || exit_vcpu(vcpu));
    }

    fn start_followups(&mut self, exit: impl Fn() + Send + 'static) {
        // A vnode notification covers one or many writes, not each queued
        // command. Coalesce follow-ups; don't create a thread per keystroke.
        // Boot-key and setup-input triggers need them without a control file.
        let timer = match FollowupTimer::new() {
            Ok(timer) => Arc::new(timer),
            Err(error) => {
                eprintln!("input follow-up wakes are off: {error}");
                return;
            }
        };
        // A resumed VM can start with a key-up still queued.
        timer.wake_by(Instant::now() + POLL_INTERVAL);
        self.followup = Some(Arc::clone(&timer));
        let fired = Arc::clone(&self.fired);
        std::thread::spawn(move || loop {
            timer.wait();
            // Ask even if another wake is already flagged: this may be the
            // last one, and a surplus exit costs nothing.
            fired.store(true, Ordering::SeqCst);
            exit();
        });
    }

    /// Any vCPU0 exit can ask while work waits; the earliest deadline stands.
    pub fn schedule_followup(&mut self, work: Option<Backlog>) {
        if let Some(deadline) = self.retry.next(work, Instant::now()) {
            if let Some(timer) = &self.followup {
                timer.wake_by(deadline);
            }
        }
    }

    pub fn canceled(&self, reason: u32, watchdog: &AtomicBool) -> bool {
        reason == EXIT_CANCELED && self.fired.swap(false, Ordering::SeqCst)
            && !watchdog.load(Ordering::SeqCst)
    }
}

// File offset, pending commands, pending keyboard reports. A guest may not
// be reading the endpoint yet. Keep retrying, but not at interactive rate.
type Backlog = (u64, usize, usize);

/// Another vCPU's doorbell can send the key-down between two retries, and only
/// the next one sends its key-up. Linux repeats a key held for 250 ms.
const STALLED_RETRY: Duration = Duration::from_millis(64);

#[derive(Default)]
struct Retry(Option<(Backlog, Instant)>);

impl Retry {
    fn next(&mut self, work: Option<Backlog>, now: Instant) -> Option<Instant> {
        let Some(work) = work else {
            self.0 = None;
            return None;
        };
        if !matches!(self.0, Some((previous, _)) if previous == work) {
            self.0 = Some((work, now));
        }
        let stalled = self.0.is_some_and(|(_, since)| now.duration_since(since) >= Duration::from_millis(100));
        Some(now + if stalled { STALLED_RETRY } else { POLL_INTERVAL })
    }
}

#[cfg(test)]
#[path = "input_control_wake/followup_tests.rs"]
mod followup_tests;

/// Arm the shared one-shot host wake for the next queued DCI5 report so a
/// paced release lands on time instead of waiting for an unrelated exit.
pub struct PointerDeadlineWake {
    vcpu: HvVcpuT,
    generation: Arc<AtomicU64>,
    boot_generation: u64,
}

impl PointerDeadlineWake {
    #[rustfmt::skip]
    pub fn new(vcpu: HvVcpuT, generation: (&Arc<AtomicU64>, u64)) -> Self { Self { vcpu, generation: Arc::clone(generation.0), boot_generation: generation.1 } }

    pub fn arm(&self, platform: &VirtPlatform, wake: &mut SetupInputHostWake) {
        let Some(deadline) = platform.xhci_pointer_report_deadline() else {
            return;
        };
        self.arm_at(deadline, wake);
    }

    /// Arm `deadline` and report whether this call installed the timer, so a
    /// caller can log its own trigger label.
    pub fn arm_at(&self, deadline: Instant, wake: &mut SetupInputHostWake) -> bool {
        let (generation, boot, vcpu) = (
            Arc::clone(&self.generation),
            self.boot_generation,
            self.vcpu,
        );
        wake.arm(deadline, move || {
            if watchdog_generation_matches(&generation, boot) {
                exit_vcpu(vcpu);
            }
        })
    }
}
fn exit_vcpu(vcpu: HvVcpuT) {
    unsafe { hv_vcpus_exit(&vcpu, 1) };
}
