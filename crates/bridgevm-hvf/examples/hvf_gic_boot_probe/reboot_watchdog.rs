//! Reboot policy, terminal PSCI actions, and boot watchdogs.

use crate::*;

#[path = "reboot_watchdog/host_diagnostic_stop.rs"]
mod host_diagnostic_stop;
#[path = "reboot_watchdog/host_term_stop.rs"]
mod host_term_stop;
pub(crate) use host_diagnostic_stop::*;
pub(crate) use host_term_stop::*;

/// What a guest SYSTEM_RESET does.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum RebootPlan {
    /// The product (BRIDGEVM_EXIT_ON_RESET): exit with `RESET_EXIT_CODE`, and
    /// the runtime starts a fresh helper.
    Recreate,
    /// Scripts and diagnostics: reset in this process, this many times.
    InProcess { max_reboots: u64 },
}

impl RebootPlan {
    pub(crate) fn from_env() -> Self {
        let max_reboots = env_u64("BRIDGEVM_BOOT_PROBE_MAX_REBOOTS", DEFAULT_MAX_REBOOTS);
        println!("PSCI SYSTEM_RESET max reboots: {max_reboots}");
        if env_flag("BRIDGEVM_EXIT_ON_RESET") {
            Self::Recreate
        } else {
            Self::InProcess { max_reboots }
        }
    }
}

/// The exit code by which this process tells its supervisor that the guest
/// requested SYSTEM_RESET. Contract shared with the runtime's
/// `run_prepared_vm` (bridgevm-hvf-runtime controlled_run.rs).
pub(crate) const RESET_EXIT_CODE: u8 = 42;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum PsciTerminalAction {
    SystemOff,
    SystemReset,
}

pub(crate) fn begin_watchdog_generation(generation: &AtomicU64) -> u64 {
    generation.fetch_add(1, Ordering::SeqCst).wrapping_add(1)
}

pub(crate) fn invalidate_watchdog_generation(generation: &AtomicU64) {
    generation.fetch_add(1, Ordering::SeqCst);
}

pub(crate) fn watchdog_generation_matches(generation: &AtomicU64, expected: u64) -> bool {
    generation.load(Ordering::SeqCst) == expected
}

pub(crate) fn spawn_boot_watchdog(
    vcpu: HvVcpuT,
    watchdog_ms: u64,
    generation: Arc<AtomicU64>,
    boot_generation: u64,
    watchdog_fired: Arc<AtomicBool>,
) {
    std::thread::spawn(move || {
        std::thread::sleep(std::time::Duration::from_millis(watchdog_ms));
        if !watchdog_generation_matches(&generation, boot_generation) {
            return;
        }
        watchdog_fired.store(true, Ordering::SeqCst);
        let v = vcpu;
        // SAFETY: Category 8 - FFI boundary. `vcpu` is a live HVF vCPU
        // handle owned by the probe until shutdown, and `&v` points to one
        // initialized handle for the duration of this call.
        unsafe {
            hv_vcpus_exit(&v, 1);
        }
    });
}

#[cfg(test)]
#[path = "reboot_watchdog/plan_tests.rs"]
mod reboot_plan_tests;
