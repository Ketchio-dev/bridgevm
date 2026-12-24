use super::*;

#[test]
fn linux_tap_retry_after_rearm() {
    use crate::live_input::LiveInputController;
    use crate::xhci_hid_input::test_support::*;
    use bridgevm_hvf::fwcfg::GuestMemoryMut;
    use bridgevm_hvf::platform_virt::FlatGuestRam;

    // Exercise the launcher's one-line tap without changing parallel tests' environment.
    if std::env::var_os("BVM_SINGLE_TAP_FIXTURE").is_none() {
        use std::io::Write;
        let path = std::env::temp_dir().join(format!("bv-tap-{}.ctl", std::process::id()));
        std::fs::File::create_new(&path).unwrap().write_all(b"KEY enter\n").unwrap();
        let child = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "probe_runtime::input_control_wake::followup_tests::linux_tap_retry_after_rearm"])
            .env("BVM_SINGLE_TAP_FIXTURE", "1")
            .env("BRIDGEVM_LINUX_KEYBOARD", "1")
            .env("BRIDGEVM_RESET_GENERATION", "0")
            .env("BRIDGEVM_INPUT_CONTROL", &path)
            .output().unwrap();
        std::fs::remove_file(path).unwrap();
        assert!(child.status.success() && String::from_utf8_lossy(&child.stdout).contains("1 passed"), "{child:?}");
        return;
    }
    let arm = |mem: &mut FlatGuestRam, trb, buf| {
        write_dci3_normal_trb(mem, trb, buf);
        assert!(mem.write_bytes(trb + 12, &0x425u32.to_le_bytes())); // Linux Normal, IOC, ISP, cycle
        assert!(mem.write_bytes(buf, &[0xaa; 8]));
    };
    for doorbell in [true, false] {
        let mut input = LiveInputController::from_env();
        let (mut platform, mut mem) = new_platform_and_ram();
        program_xhci_bar0(&mut platform, &mut mem);
        let event = configure_dci3_interrupt_in_over_bar0(&mut platform, &mut mem);
        platform.set_xhci_report_interval(Duration::from_millis(crate::XHCI_REPORT_INTERVAL_DEFAULT_MS));
        let mut retry = Retry::default();
        let start = Instant::now();
        input.tick(&mut platform, &mut mem, start, true);
        let stalled = input.followup(&platform);
        assert_eq!(stalled, Some((10, 0, 2))); // command consumed; both reports waiting
        assert_eq!(retry.next(stalled, start), Some(start + POLL_INTERVAL));
        let blocked = start + Duration::from_millis(110);
        input.tick(&mut platform, &mut mem, blocked, true);
        assert_eq!(input.followup(&platform), stalled);
        let press = retry.next(stalled, blocked).unwrap();
        assert_eq!(press - blocked, Duration::from_millis(250));

        // Automation samples the backlog before the pre-run drain. One TD at a time.
        arm(&mut mem, DCI3_RING, DCI3_KEY_BUFFER);
        input.tick(&mut platform, &mut mem, press, true);
        let next = retry.next(input.followup(&platform), press).unwrap();
        platform.set_host_now(press);
        platform.drain_xhci_setup_input_reports(&mut mem);
        assert_eq!(read_bytes(&mem, DCI3_KEY_BUFFER, 8), [0, 0, 0x28, 0, 0, 0, 0, 0]);
        assert_eq!(platform.pending_keyboard_reports(), 1);
        assert_success_dci3_transfer_event_for_trb(&mem, EVENT_RING + event * TRB_SIZE, DCI3_RING);
        if doorbell {
            acknowledge_event_ring_dequeue(&mut platform, &mut mem, event + 1);
        }
        arm(&mut mem, DCI3_RING + TRB_SIZE, DCI3_RELEASE_BUFFER);
        if doorbell {
            ring_dci3_doorbell(&mut platform, &mut mem);
        }
        assert_eq!(next - press, POLL_INTERVAL, "press completed but retry stayed stalled");
        input.tick(&mut platform, &mut mem, next, true);
        assert_eq!(read_bytes(&mem, DCI3_RELEASE_BUFFER, 8), [0xaa; 8], "keep pacing");
        let release = retry.next(input.followup(&platform), next).unwrap();
        assert_eq!(release - next, POLL_INTERVAL);
        input.tick(&mut platform, &mut mem, release, true);
        assert_eq!(read_bytes(&mem, DCI3_RELEASE_BUFFER, 8), [0; 8]);
        assert_success_dci3_transfer_event_for_trb(
            &mem, EVENT_RING + (event + 1) * TRB_SIZE, DCI3_RING + TRB_SIZE,
        );
        assert_eq!(platform.xhci_setup_input_report_stats().queued_actions, 1);
        assert_eq!(input.followup(&platform), None);
    }
}

#[test]
fn every_exit_with_a_report_waiting_shares_one_wake() {
    let (send, receive) = mpsc::sync_channel(1);
    let mut wake = InputControlWake::new();
    wake.followup = Some(send);
    // A boot key the guest never reads: no control file, no queued command.
    wake.schedule_followup(Some((0, 0, 2)));
    let due = receive.try_recv().expect("a waiting report asks for a wake");
    wake.schedule_followup(Some((0, 0, 2)));
    assert!(receive.try_recv().is_err(), "one wake covers later exits");
    std::thread::sleep(due.saturating_duration_since(Instant::now()) + Duration::from_millis(1));
    wake.schedule_followup(Some((0, 0, 1)));
    assert!(receive.try_recv().is_ok(), "the next report asks again");
    wake.schedule_followup(None);
    assert!(receive.try_recv().is_err());
}

#[test]
fn a_blocked_endpoint_backs_off_until_progress_or_new_input() {
    let mut retry = Retry::default();
    let start = Instant::now();
    let mut delay = |ms, work| {
        let now = start + Duration::from_millis(ms);
        retry.next(work, now).map(|due| due - now)
    };
    let pending = Some((8, 1, 2));
    assert_eq!(delay(0, pending), Some(POLL_INTERVAL));
    assert_eq!(delay(32, pending), Some(POLL_INTERVAL));
    assert_eq!(delay(110, pending), Some(Duration::from_millis(250)));
    assert_eq!(delay(360, Some((8, 1, 1))), Some(POLL_INTERVAL));
    assert_eq!(delay(710, Some((16, 1, 1))), Some(POLL_INTERVAL));
    assert_eq!(delay(720, None), None);
    assert_eq!(delay(1200, Some((16, 1, 1))), Some(POLL_INTERVAL));
}

#[test]
fn a_new_burst_brings_forward_a_slow_retry_and_leaves_no_timer() {
    let (requests, receive) = mpsc::sync_channel(1);
    let (wake, fired) = mpsc::channel();
    let worker = std::thread::spawn(move || run_followups(receive, || wake.send(()).unwrap()));
    requests.send(Instant::now() + Duration::from_secs(60)).unwrap();
    requests.send(Instant::now()).unwrap();
    fired.recv_timeout(Duration::from_secs(5)).unwrap();
    drop(requests);
    worker.join().unwrap();
    assert_eq!(fired.try_recv(), Err(mpsc::TryRecvError::Disconnected));
}
