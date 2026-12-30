//! Wake vCPU0 on live input and while a burst still needs device ticks.

use std::sync::atomic::AtomicU64;
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc,
};
use std::time::{Duration, Instant};

use crate::live_input::POLL_INTERVAL;

use bridgevm_hvf::fwcfg::GuestMemoryMut;
use bridgevm_hvf::platform_virt::VirtPlatform;

use crate::live_input::InputControlFile;
use crate::probe_env::XHCI_POINTER_REPORT_INTERVAL;
use crate::xhci_hid_input::SetupInputHostWake;
use crate::{hv_vcpus_exit, watchdog_generation_matches, HvVcpuT, EXIT_CANCELED};

#[path = "input_control_wake/vnode.rs"]
mod vnode;
#[path = "input_control_wake/followup_timer.rs"]
pub(crate) mod followup_timer;
use followup_timer::FollowupTimer;

pub struct InputControlWake {
    fired: Arc<AtomicBool>,
    followup: Option<Arc<FollowupTimer>>,
    retry: Retry<Backlog>,
    input_until: Option<Instant>,
    /// Keyed by the pointer reports sent so far.
    pointer_retry: Retry<u64>,
}

impl InputControlWake {
    pub fn new() -> Self {
        Self {
            fired: Arc::new(AtomicBool::new(false)),
            followup: None,
            retry: Retry::default(),
            input_until: None,
            pointer_retry: Retry::default(),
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
        std::thread::spawn(move || {
            followup_timer::run_on_time();
            loop {
                timer.wait();
                // Ask even if another wake is already flagged: this may be the
                // last one, and a surplus exit costs nothing.
                fired.store(true, Ordering::SeqCst);
                exit();
            }
        });
    }

    /// Any vCPU0 exit can ask while work waits; the earliest deadline stands.
    pub fn schedule_followup(&mut self, work: Option<Backlog>, now: Instant) {
        if let Some(deadline) = self.retry.next(work, now) {
            self.wake_by(deadline);
        }
    }

    /// Send the pointer report that is due and wake vCPU0 for the next one. It
    /// is sent here, not left to the pre-run drain, because its successor's
    /// deadline starts from it and an idle guest gives no later chance to ask.
    pub fn schedule_pointer(
        &mut self,
        platform: &mut VirtPlatform,
        mem: &mut dyn GuestMemoryMut,
        now: Instant,
    ) {
        if platform.has_pending_pointer_reports() {
            platform.set_host_now(now);
            platform.drain_xhci_pointer_input_reports(mem);
        }
        if !platform.has_pending_pointer_reports() {
            self.pointer_retry = Retry::default();
            return;
        }
        let sent = platform.xhci_pointer_input_report_stats().emitted_reports();
        let stalled = self.pointer_retry.stalled(sent, now);
        let deadline = match platform.xhci_pointer_report_deadline() {
            Some(due) if due > now => due,
            // Due, but the guest has no transfer ready. Its doorbell sends the
            // report from any vCPU; this wake is for the reports after it.
            _ if stalled => now + STALLED_RETRY,
            _ => now + XHCI_POINTER_REPORT_INTERVAL,
        };
        self.wake_by(deadline);
    }

    /// The first frame after input can take 125 ms on a throttled host.
    /// Wake at half-frame intervals for the first two desktop ticks.
    /// Reuse the stream timer so earlier input deadlines still win.
    pub fn schedule_display(&mut self, now: Instant, sent_input: bool) {
        if sent_input {
            self.input_until = Some(now + Duration::from_secs(1) / 30);
        }
        if self.input_until.is_some_and(|until| now < until) {
            self.wake_by(now + Duration::from_secs(1) / 120);
        } else if bridgevm_hvf::display_fb::activity::streaming() {
            // Just past Windows' 15.625 ms desktop timer.
            self.wake_by(now + Duration::from_secs(1) / 60);
        }
    }

    pub fn wake_by(&self, deadline: Instant) {
        if let Some(timer) = &self.followup {
            timer.wake_by(deadline);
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

struct Retry<W>(Option<(W, Instant)>);

impl<W> Default for Retry<W> {
    fn default() -> Self {
        Self(None)
    }
}

impl<W: PartialEq> Retry<W> {
    /// Whether `work` has been the same for 100 ms.
    fn stalled(&mut self, work: W, now: Instant) -> bool {
        match &self.0 {
            Some((previous, since)) if *previous == work => {
                now.duration_since(*since) >= Duration::from_millis(100)
            }
            _ => {
                self.0 = Some((work, now));
                false
            }
        }
    }
}

impl Retry<Backlog> {
    fn next(&mut self, work: Option<Backlog>, now: Instant) -> Option<Instant> {
        let Some(work) = work else {
            self.0 = None;
            return None;
        };
        Some(now + if self.stalled(work, now) { STALLED_RETRY } else { POLL_INTERVAL })
    }
}

#[cfg(test)]
#[path = "input_control_wake/followup_tests.rs"]
mod followup_tests;
#[cfg(test)]
#[path = "input_control_wake/pointer_wake_tests.rs"]
mod pointer_wake_tests;

/// Arm the shared one-shot host wake for a boot trigger's delay or checkpoint.
/// Queued pointer reports use `InputControlWake::schedule_pointer`.
pub struct PointerDeadlineWake {
    vcpu: HvVcpuT,
    generation: Arc<AtomicU64>,
    boot_generation: u64,
}

impl PointerDeadlineWake {
    #[rustfmt::skip]
    pub fn new(vcpu: HvVcpuT, generation: (&Arc<AtomicU64>, u64)) -> Self { Self { vcpu, generation: Arc::clone(generation.0), boot_generation: generation.1 } }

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
