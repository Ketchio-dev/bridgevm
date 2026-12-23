//! Host vblank waker for `BRIDGEVM_VBLANK_HZ` pacing.
//!
//! The device parks the viogpu3d vsync NOP and the per-exit drain retires it
//! once its interval elapses — but the drain only runs when a vCPU exits, and
//! with the in-kernel GIC an idle/WFI guest can go seconds-to-minutes without
//! one (the earlier `BRIDGEVM_VBLANK_HZ=120` boot freeze: driver init waits on
//! NOP completions while exits sit at vtimer-only rates). This waker bounds
//! retire latency the way `ServiceWake` bounds service-tick latency: a thread
//! waits on the device's platform-lock-free `VblankWakeState` (never the platform mutex —
//! vCPU threads hold that almost continuously under 3D load, which is what
//! sank every lock-taking host pacer variant) and forces ONE vCPU exit only
//! when a parked NOP's deadline has actually passed. Under 3D load the guest
//! exits constantly and the drain retires on time, so this thread fires only
//! while the guest idles — worst case `BRIDGEVM_VBLANK_HZ` exits/sec, far
//! below the exit-storm regimes that crashed earlier attempts.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::Instant;

use bridgevm_hvf::virtio_gpu::VblankWakeState;

use super::{HvVcpuT, EXIT_CANCELED};

#[path = "vblank_wake/waiter.rs"]
mod waiter;

#[cfg(test)]
#[path = "vblank_wake/tests.rs"]
mod tests;

pub struct VblankWake {
    fired: Arc<AtomicBool>,
    /// Set once the waiter thread runs.
    state: Option<Arc<VblankWakeState>>,
}

impl VblankWake {
    pub fn new() -> Self {
        Self {
            fired: Arc::new(AtomicBool::new(false)),
            state: None,
        }
    }

    /// Idempotently start the waker thread. Like `ServiceWake`, it must be
    /// created OUTSIDE the reboot loop and lives for the probe's lifetime;
    /// the vCPU handle stays valid across reboot-loop resets, and the device
    /// republishes `state` as parked NOPs come and go.
    pub fn ensure_started(&mut self, vcpu: HvVcpuT, state: Arc<VblankWakeState>) {
        if self.state.is_some() {
            return;
        }
        self.state = Some(Arc::clone(&state));
        let fired = Arc::clone(&self.fired);
        std::thread::spawn(move || waiter::run(vcpu, state, fired));
    }

    pub fn canceled_by_vblank_wake(&self, exit_reason: u32, watchdog_fired: &AtomicBool) -> bool {
        if exit_reason != EXIT_CANCELED || !self.fired.swap(false, Ordering::SeqCst) {
            return false;
        }
        if let Some(state) = &self.state {
            state.rearm_after_claim(Instant::now());
        }
        !watchdog_fired.load(Ordering::SeqCst)
    }
}
