use super::*;
use std::sync::mpsc::channel;

const WAIT: Duration = Duration::from_secs(3);
/// Long enough to see a thread that should be blocked run on.
const BLOCKED: Duration = Duration::from_millis(100);

pub(crate) fn controls(count: u64) -> Vec<Arc<VcpuControl>> {
    let indexes = 1..=count;
    indexes.map(|index| Arc::new(VcpuControl::new(index))).collect()
}

fn set(count: u64) -> SecondaryVcpuSet {
    let platform = VirtPlatform::new(bridgevm_hvf::dtb::VirtFdtConfig::default());
    SecondaryVcpuSet {
        shared: Arc::new(SecondaryShared {
            shutdown: AtomicBool::new(false),
            terminal: SecondaryTerminalSignal::new(),
            controls: controls(count),
            primary_vcpu: 0,
            ram_base: 0,
            ram_size: 0,
            platform: Arc::new(Mutex::new(platform)),
            pre_run_drain_pending: AtomicBool::new(true),
            max_exits: u64::MAX,
        }),
        handles: Vec::new(),
    }
}

/// Parks a thread as CPU `index`'s owner does while its PSCI state is Off,
/// then runs `on_shutdown` on it.
fn park_owner(
    set: &mut SecondaryVcpuSet,
    index: usize,
    on_shutdown: impl FnOnce() + Send + 'static,
) {
    let shared = Arc::clone(&set.shared);
    let (parked_tx, parked_rx) = channel();
    set.handles.push(thread::spawn(move || {
        let control = &shared.controls[index];
        let state = control.state.lock().unwrap();
        parked_tx.send(()).unwrap();
        let (state, waited) = control
            .condvar
            .wait_timeout_while(state, WAIT, |_| !shared.shutdown.load(Ordering::SeqCst))
            .unwrap();
        drop(state);
        assert!(!waited.timed_out(), "the shutdown wake was lost");
        on_shutdown();
    }));
    parked_rx.recv_timeout(WAIT).unwrap();
}

#[test]
fn a_vcpu_handle_cannot_be_withdrawn_while_shutdown_uses_it() {
    let control = Arc::new(VcpuControl::new(1));
    control.publish_vcpu(0x1234);
    let owner = Arc::clone(&control);
    let (withdrawn_tx, withdrawn_rx) = channel();
    let mut withdraw = None;
    control.with_published_vcpu(|vcpu| {
        assert_eq!(vcpu, 0x1234);
        withdraw = Some(thread::spawn(move || {
            owner.withdraw_vcpu(0x1234);
            withdrawn_tx.send(()).unwrap();
        }));
        assert!(withdrawn_rx.recv_timeout(BLOCKED).is_err());
    });
    withdraw.unwrap().join().unwrap();
    assert_eq!(*control.vcpu.lock().unwrap(), None);
}

#[test]
fn the_first_terminal_psci_request_of_a_secondary_wins() {
    let signal = SecondaryTerminalSignal::new();
    assert_eq!(signal.action(), None);
    assert!(signal.record(PSCI_SYSTEM_OFF));
    assert!(!signal.record(PSCI_SYSTEM_RESET));
    assert_eq!(signal.action(), Some(PsciTerminalAction::SystemOff));
}

#[test]
fn automation_runs_first_then_only_after_serial_output_or_a_host_tick() {
    let mut gate = AutomationGate::new(false);
    assert!(gate.should_check(false));
    gate.note_checked();
    assert!(!gate.should_check(false));
    assert!(gate.should_check(true));
    gate.mark_serial_output_dirty();
    assert!(gate.should_check(false));

    let mut always = AutomationGate::new(true);
    always.note_checked();
    assert!(always.should_check(false));
}

/// The lost-wake window: the owner has checked its Off state but does not
/// wait yet.
#[test]
fn a_shutdown_wake_waits_for_the_owners_state_lock() {
    let control = Arc::new(VcpuControl::new(1));
    let state = control.state.lock().unwrap();
    let notifier = Arc::clone(&control);
    let (notified_tx, notified_rx) = channel();
    let notifier = thread::spawn(move || {
        notifier.notify_shutdown();
        notified_tx.send(()).unwrap();
    });
    assert!(notified_rx.recv_timeout(BLOCKED).is_err());
    let (state, waited) = control.condvar.wait_timeout(state, WAIT).unwrap();
    drop(state);
    notifier.join().unwrap();
    assert!(!waited.timed_out());
}

/// A panicked owner is a fatal run error, not a panic of the stop path, and
/// no owner is left running behind it.
#[test]
fn every_owner_is_joined_before_the_stop_result() {
    for panics in [&[false][..], &[true], &[false, true], &[true, true]] {
        let mut set = set(panics.len() as u64 + 1);
        for (index, &panics) in panics.iter().enumerate() {
            park_owner(&mut set, index, move || assert!(!panics, "synthetic owner panic"));
        }
        let finished = Arc::new(AtomicBool::new(false));
        let last = Arc::clone(&finished);
        park_owner(&mut set, panics.len(), move || {
            thread::sleep(BLOCKED);
            last.store(true, Ordering::SeqCst);
        });
        let stopped = set.shutdown_and_join();
        assert!(finished.load(Ordering::SeqCst), "{panics:?}");
        assert_eq!(stopped.run_error, panics.contains(&true), "{panics:?}");
        assert_eq!(stopped.exit_counts.len(), panics.len() + 1);
    }
}

/// Guest RAM is declared before the set, so it outlives the owners when vCPU0
/// panics or a later spawn fails.
#[test]
fn dropping_the_set_joins_its_owners() {
    let finished = Arc::new(AtomicU64::new(0));
    let owners_finished = Arc::clone(&finished);
    let unwound = std::panic::catch_unwind(std::panic::AssertUnwindSafe(move || {
        let mut set = set(3);
        for index in 0..2 {
            let finished = Arc::clone(&owners_finished);
            park_owner(&mut set, index, move || {
                thread::sleep(BLOCKED);
                finished.fetch_add(1, Ordering::SeqCst);
            });
        }
        panic!("synthetic CPU0 failure");
    }));
    assert!(unwound.is_err());
    assert_eq!(finished.load(Ordering::SeqCst), 2);
}

/// A secondary's failure can surface only at the join, after vCPU0 accepted a
/// guest reset: the VM must stop, not reboot.
#[test]
fn a_failed_secondary_stops_the_vm_instead_of_a_reset() {
    let failed = set(2);
    failed.shared.controls[1].run_error.store(true, Ordering::SeqCst);
    assert_eq!(failed.failed_cpu(), Some(2));
    let failed = failed.shutdown_and_join();
    let healthy = set(2).shutdown_and_join();
    let secondary = "secondary vCPU fatal run error";
    for (stop, already_fatal, expected) in [
        (&healthy, false, (false, true, "first")),
        (&healthy, true, (true, false, "first")),
        (&failed, false, (true, false, secondary)),
        (&failed, true, (true, false, "first")),
    ] {
        let (mut fatal, mut reset, mut reason) = (already_fatal, true, "first".to_string());
        stop.merge_run_error(&mut fatal, &mut reset, &mut reason);
        assert_eq!((fatal, reset, reason.as_str()), expected);
    }
}

#[test]
fn a_vcpu_thread_runs_at_user_initiated_qos() {
    let qos = thread::spawn(|| {
        raise_vcpu_qos();
        let mut class = libc::qos_class_t::QOS_CLASS_UNSPECIFIED;
        let mut relative = 0;
        // SAFETY: reads the calling thread's own QoS into two locals.
        let status = unsafe {
            libc::pthread_get_qos_class_np(libc::pthread_self(), &mut class, &mut relative)
        };
        assert_eq!(status, 0);
        class as u32
    });
    let expected = libc::qos_class_t::QOS_CLASS_USER_INITIATED as u32;
    assert_eq!(qos.join().unwrap(), expected);
}
