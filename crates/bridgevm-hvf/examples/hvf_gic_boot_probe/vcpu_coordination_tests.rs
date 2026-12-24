#[path = "vcpu_coordination/shutdown_tests.rs"]
mod shutdown_tests;
use super::*;

#[test]
fn secondary_vcpu_handle_cannot_withdraw_during_shutdown_action() {
    let control = Arc::new(VcpuControl::new(1));
    let fake_handle = 0x1234;
    let (action_entered_tx, action_entered_rx) = std::sync::mpsc::channel();
    let (release_action_tx, release_action_rx) = std::sync::mpsc::channel();
    let (withdraw_started_tx, withdraw_started_rx) = std::sync::mpsc::channel();
    let (withdraw_done_tx, withdraw_done_rx) = std::sync::mpsc::channel();

    control.publish_vcpu(fake_handle);
    let action_control = Arc::clone(&control);
    let action_thread = thread::spawn(move || {
        let _ = action_control.with_published_vcpu(|vcpu| {
            assert_eq!(vcpu, fake_handle);
            action_entered_tx.send(()).unwrap();
            release_action_rx.recv().unwrap();
        });
    });
    action_entered_rx.recv().unwrap();

    let withdraw_control = Arc::clone(&control);
    let withdraw_thread = thread::spawn(move || {
        withdraw_started_tx.send(()).unwrap();
        withdraw_control.withdraw_vcpu(fake_handle);
        withdraw_done_tx.send(()).unwrap();
    });
    withdraw_started_rx.recv().unwrap();
    let withdrawal_while_locked = withdraw_done_rx.recv_timeout(Duration::from_millis(25));

    release_action_tx.send(()).unwrap();
    action_thread.join().unwrap();
    if withdrawal_while_locked.is_err() {
        withdraw_done_rx.recv().unwrap();
    }
    withdraw_thread.join().unwrap();
    assert!(
        matches!(
            withdrawal_while_locked,
            Err(std::sync::mpsc::RecvTimeoutError::Timeout)
        ),
        "withdrawal completed while a shutdown action held the handle"
    );
    assert_eq!(*control.vcpu.lock().unwrap(), None);
}

#[test]
fn secondary_terminal_signal_preserves_the_first_system_request() {
    let signal = SecondaryTerminalSignal::new();

    assert_eq!(signal.action(), None);
    assert!(signal.record(PSCI_SYSTEM_OFF));
    assert!(!signal.record(PSCI_SYSTEM_RESET));
    assert_eq!(signal.action(), Some(PsciTerminalAction::SystemOff));
}

#[test]
fn secondary_terminal_signal_accepts_a_system_reset_request() {
    let signal = SecondaryTerminalSignal::new();

    assert!(signal.record(PSCI_SYSTEM_RESET));
    assert_eq!(signal.action(), Some(PsciTerminalAction::SystemReset));
}
