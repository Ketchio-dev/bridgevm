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

pub(crate) fn env_flag(name: &str) -> bool {
    std::env::var(name)
        .ok()
        .and_then(|value| parse_flag(&value))
        .unwrap_or(false)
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

/// Between consecutive HID interrupt-IN reports, in host time: Windows drops
/// keystrokes when a burst of reports lands microseconds apart.
pub(crate) const XHCI_REPORT_INTERVAL_DEFAULT_MS: u64 = 30;

/// Between the reports of typed text: just under one input tick
/// (`live_input::POLL_INTERVAL`), as the default above is just under two, so a
/// report is due whenever a tick comes.
pub(crate) const XHCI_TEXT_REPORT_INTERVAL: std::time::Duration =
    std::time::Duration::from_millis(15);

/// Pointer reports are spaced at most 4 ms apart (250 Hz), above any host
/// event rate; adjacent moves are coalesced before they get here.
pub(crate) const XHCI_POINTER_REPORT_INTERVAL: std::time::Duration =
    std::time::Duration::from_millis(4);
