//! Reboot-policy and PSCI terminal-action tests.

use crate::*;

#[test]
fn a_run_has_no_exit_cap_unless_one_is_requested() {
    // 50,000,000 was the default: about 4 h at 3,450 exits/s, a day at 560.
    assert_eq!(exit_cap(None), u64::MAX);
    assert_eq!(exit_cap(Some(150_000_000)), 150_000_000);
    assert_eq!(exit_cap(Some(0)), 1);
}

#[test]
fn a_finished_boots_watchdog_no_longer_matches() {
    let generation = AtomicU64::new(7);
    assert!(watchdog_generation_matches(&generation, 7));
    assert!(!watchdog_generation_matches(&generation, 6));
    let boot_generation = begin_watchdog_generation(&generation);
    assert!(watchdog_generation_matches(&generation, boot_generation));
    invalidate_watchdog_generation(&generation);
    assert!(!watchdog_generation_matches(&generation, boot_generation));
}
