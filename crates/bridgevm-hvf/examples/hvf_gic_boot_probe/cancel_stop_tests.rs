use super::*;

#[test]
fn a_canceled_exit_stops_the_run_only_for_a_flag_that_names_itself() {
    for (flags, reason) in [
        ([false, false, false], None),
        ([true, false, false], Some("watchdog (CANCELED)")),
        ([false, true, false], Some("host diagnostic stop requested")),
        ([false, false, true], Some("host stop requested (SIGTERM)")),
    ] {
        let [watchdog, diagnostic, term] = flags.map(AtomicBool::new);
        let diagnostic = Arc::new(diagnostic);
        assert_eq!(
            cancel_stop_reason(&watchdog, Some(&diagnostic), &term),
            reason
        );
    }
}
