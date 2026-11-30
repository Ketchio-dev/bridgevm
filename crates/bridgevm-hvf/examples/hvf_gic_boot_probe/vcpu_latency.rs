//! While the guest presents frames, each vCPU thread runs at timer latency tier 0.
//!
//! Windows' desktop window manager paces its frames with a 15.625 ms timed wait. A vCPU waiting in
//! WFI sleeps in the host kernel, and macOS coalesces that wakeup: the wait ended 7.82 ms late on the
//! development Mac, so Windows drew ~52 frames a second instead of 64. Latency tier 0 cut the
//! lateness to 2.01 ms (dfps2, 2026-11-04); QoS classes do not change it. Tier 0 costs wakeup
//! precision, so it is set only while frames stream (`display_fb::activity`) and put back to tier 1,
//! which measures the same as an unset thread, once they stop. `BRIDGEVM_VCPU_LATENCY=default`
//! turns this off.

use std::cell::Cell;
use std::sync::OnceLock;

const THREAD_LATENCY_QOS_POLICY: u32 = 7;
const LATENCY_QOS_TIER_0: i32 = 0x00FF_0001;
const LATENCY_QOS_TIER_1: i32 = 0x00FF_0002;

extern "C" {
    fn mach_thread_self() -> u32;
    fn thread_policy_set(thread: u32, flavor: u32, policy: *mut i32, count: u32) -> i32;
}

fn enabled() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| std::env::var("BRIDGEVM_VCPU_LATENCY").as_deref() != Ok("default"))
}

thread_local! {
    /// This thread's port (0 until first used) and whether it runs at tier 0.
    static STATE: Cell<(u32, bool)> = const { Cell::new((0, false)) };
}

/// Before each hv_vcpu_run: follow the display's frame stream.
#[inline]
pub(crate) fn before_run() {
    if !enabled() {
        return;
    }
    let want = bridgevm_hvf::display_fb::activity::streaming();
    STATE.with(|state| {
        let (mut port, tier0) = state.get();
        if want == tier0 {
            return;
        }
        if port == 0 {
            // SAFETY: returns this thread's port; the reference lives as long as the thread.
            port = unsafe { mach_thread_self() };
        }
        let mut tier = if want {
            LATENCY_QOS_TIER_0
        } else {
            LATENCY_QOS_TIER_1
        };
        // SAFETY: a one-word policy for this thread's own port.
        let status = unsafe { thread_policy_set(port, THREAD_LATENCY_QOS_POLICY, &mut tier, 1) };
        if status != 0 {
            static LOGGED: std::sync::Once = std::sync::Once::new();
            LOGGED.call_once(|| {
                eprintln!(
                    "vCPU timer latency: not changed ({status}); frames keep the default pacing"
                )
            });
        }
        // Not retried on failure: a failing call would otherwise run before every guest entry.
        state.set((port, want));
    });
}
