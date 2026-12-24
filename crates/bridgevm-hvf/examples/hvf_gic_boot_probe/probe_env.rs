//! Probe environment parsing and report interval configuration.


pub(crate) fn parse_u64(s: &str) -> Option<u64> {
    let s = s.trim();
    if let Some(h) = s.strip_prefix("0x").or_else(|| s.strip_prefix("0X")) {
        u64::from_str_radix(h, 16).ok()
    } else {
        s.parse().ok()
    }
}

pub(crate) fn env_u64(name: &str, default: u64) -> u64 {
    std::env::var(name)
        .ok()
        .and_then(|s| parse_u64(&s))
        .unwrap_or(default)
}

/// The per-vCPU exit count at which the run stops. A diagnostic run asks for
/// one; without the request there is none, because a VM in daily use makes
/// 500-3500 exits a second on a vCPU and any fixed count ends it within hours.
pub(crate) fn exit_cap(requested: Option<u64>) -> u64 {
    requested.map_or(u64::MAX, |cap| cap.max(1))
}

pub(crate) fn env_optional_u64(name: &str) -> Option<u64> {
    std::env::var(name).ok().and_then(|s| parse_u64(&s))
}

pub(crate) fn env_flag(name: &str) -> bool {
    std::env::var(name)
        .ok()
        .and_then(|value| parse_flag(&value))
        .unwrap_or(false)
}

pub(crate) fn env_flag_default(name: &str, default: bool) -> bool {
    std::env::var(name)
        .ok()
        .and_then(|value| parse_flag(&value))
        .unwrap_or(default)
}

pub(crate) fn parse_flag(value: &str) -> Option<bool> {
    let value = value.trim();
    if value == "1"
        || value.eq_ignore_ascii_case("true")
        || value.eq_ignore_ascii_case("yes")
        || value.eq_ignore_ascii_case("on")
    {
        Some(true)
    } else if value == "0"
        || value.eq_ignore_ascii_case("false")
        || value.eq_ignore_ascii_case("no")
        || value.eq_ignore_ascii_case("off")
    {
        Some(false)
    } else {
        None
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct RebootPlan {
    pub(crate) max_reboots: u64,
    /// PLAN.md R1: the product reset is process recreation. When set
    /// (BRIDGEVM_EXIT_ON_RESET), a guest SYSTEM_RESET ends this process
    /// with exit code 42 for the supervisor instead of resetting in
    /// process; the in-process reboot path remains the diagnostic mode.
    pub(crate) exit_on_reset: bool,
}

pub(crate) const XHCI_REPORT_INTERVAL_ENV: &str = "BRIDGEVM_XHCI_REPORT_INTERVAL_MS";

pub(crate) const XHCI_REPORT_INTERVAL_DEFAULT_MS: u64 = 30;

pub(crate) const XHCI_REPORT_INTERVAL_MAX_MS: u64 = 10_000;

/// Between the reports of typed text: just under one input tick
/// (`live_input::POLL_INTERVAL`), as the default above is just under two, so a
/// report is due whenever a tick comes.
pub(crate) const XHCI_TEXT_REPORT_INTERVAL: std::time::Duration =
    std::time::Duration::from_millis(15);

/// Pointer reports are spaced at most 4 ms apart (250 Hz), above any host
/// event rate; adjacent moves are coalesced before they get here.
pub(crate) const XHCI_POINTER_REPORT_INTERVAL: std::time::Duration =
    std::time::Duration::from_millis(4);

/// Minimum host-time spacing between consecutive HID interrupt-IN reports, from
/// `BRIDGEVM_XHCI_REPORT_INTERVAL_MS` (default 30 ms; `0` disables pacing).
/// Windows drops keystrokes when a burst of reports lands microseconds apart, so
/// live runs throttle emission. Parsed leniently like the other optional
/// `BRIDGEVM_XHCI_*` knobs: a missing/invalid value falls back to the default.
pub(crate) fn parse_xhci_report_interval_env() -> std::time::Duration {
    let ms = match std::env::var(XHCI_REPORT_INTERVAL_ENV) {
        Ok(value) => match value.trim().parse::<u64>() {
            Ok(ms) if ms <= XHCI_REPORT_INTERVAL_MAX_MS => ms,
            Ok(ms) => {
                println!(
                    "{XHCI_REPORT_INTERVAL_ENV}={ms} exceeds max {XHCI_REPORT_INTERVAL_MAX_MS}; clamping"
                );
                XHCI_REPORT_INTERVAL_MAX_MS
            }
            Err(_) => {
                println!(
                    "{XHCI_REPORT_INTERVAL_ENV}='{}' invalid; using default {XHCI_REPORT_INTERVAL_DEFAULT_MS}",
                    value.trim()
                );
                XHCI_REPORT_INTERVAL_DEFAULT_MS
            }
        },
        Err(_) => XHCI_REPORT_INTERVAL_DEFAULT_MS,
    };
    std::time::Duration::from_millis(ms)
}
