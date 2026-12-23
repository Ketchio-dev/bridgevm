use super::*;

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
