//! The microphone source with fake input queues: no test opens a device.

use super::*;

const MS: usize = BYTES_PER_MS;

/// Logs "open" when the supervisor opens a queue and "close" when it drops it.
fn logging_opener(log: &Arc<Mutex<Vec<&'static str>>>) -> OpenInput {
    struct Running(Arc<Mutex<Vec<&'static str>>>);
    impl Drop for Running {
        fn drop(&mut self) {
            self.0.lock().unwrap().push("close");
        }
    }
    let log = Arc::clone(log);
    Box::new(move |_ring| {
        log.lock().unwrap().push("open");
        Ok(Box::new(Running(Arc::clone(&log))) as RunningInput)
    })
}

/// `open`, which then waits for `gate` before it returns.
fn gated(mut open: OpenInput, gate: &Arc<Mutex<()>>) -> OpenInput {
    let gate = Arc::clone(gate);
    Box::new(move |ring| {
        let opened = open(ring);
        drop(gate.lock().unwrap());
        opened
    })
}

fn wait_for(what: &str, done: impl Fn() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(10);
    while !done() {
        assert!(Instant::now() < deadline, "timed out waiting for {what}");
        thread::sleep(Duration::from_millis(1));
    }
}

/// Frames whose four bytes are their own index, from `first`, for `ms`.
fn frames(first: u32, ms: usize) -> Vec<u8> {
    (first..first + ms as u32 * 48)
        .flat_map(u32::to_le_bytes)
        .collect()
}

fn read(source: &mut MicrophoneSource, out: &mut [u8]) -> usize {
    source.read_pcm(out, 48_000, 2, 16)
}

#[test]
fn the_input_opens_only_while_the_guest_captures_and_closes_after_the_grace() {
    let log = Arc::new(Mutex::new(Vec::new()));
    let grace = Duration::from_millis(200);
    let mut source = MicrophoneSource::new(logging_opener(&log), grace).unwrap();
    thread::sleep(Duration::from_millis(20));
    assert!(
        log.lock().unwrap().is_empty(),
        "nothing opens before the guest captures"
    );
    source.stream_started();
    wait_for("open", || log.lock().unwrap().len() == 1);
    // A restart within the grace keeps the queue open.
    source.stream_stopped();
    thread::sleep(grace / 4);
    source.stream_started();
    thread::sleep(grace * 2);
    assert_eq!(*log.lock().unwrap(), ["open"]);
    let stopped = Instant::now();
    source.stream_stopped();
    wait_for("close", || log.lock().unwrap().len() == 2);
    assert!(stopped.elapsed() >= grace, "closed before the grace ended");
    // The next capture opens a new queue, on the then-default input; drop closes it.
    source.stream_started();
    wait_for("reopen", || log.lock().unwrap().len() == 3);
    drop(source);
    assert_eq!(*log.lock().unwrap(), ["open", "close", "open", "close"]);
}

#[test]
fn a_paused_vm_lets_go_of_the_mac_microphone_and_takes_it_again_on_resume() {
    let log = Arc::new(Mutex::new(Vec::new()));
    let grace = Duration::from_millis(100);
    let paused = Arc::new(AtomicBool::new(false));
    let pause = Arc::clone(&paused);
    let mut source = MicrophoneSource::with(logging_opener(&log), grace, STALL, move || {
        pause.load(Ordering::Acquire)
    })
    .unwrap();
    source.stream_started();
    wait_for("open", || log.lock().unwrap().len() == 1);
    // The guest is still capturing when it is paused; nothing else happens.
    paused.store(true, Ordering::Release);
    wait_for("close while paused", || log.lock().unwrap().len() == 2);
    paused.store(false, Ordering::Release);
    wait_for("reopen on resume", || log.lock().unwrap().len() == 3);
    drop(source);
    assert_eq!(*log.lock().unwrap(), ["open", "close", "open", "close"]);
}

/// The input queue keeps recording for the grace after the VM pauses, but Windows reads nothing until it
/// resumes, maybe hours later. What the room said then is not handed to Windows as its first audio.
#[test]
fn audio_recorded_while_the_vm_was_paused_is_not_read_after_it_resumes() {
    let log = Arc::new(Mutex::new(Vec::new()));
    let rings = Arc::new(Mutex::new(Vec::new()));
    let mut open = logging_opener(&log);
    let opened = Arc::clone(&rings);
    let open: OpenInput = Box::new(move |ring| {
        opened.lock().unwrap().push(Arc::clone(&ring));
        open(ring)
    });
    let paused = Arc::new(AtomicBool::new(false));
    let pause = Arc::clone(&paused);
    let grace = Duration::from_millis(100);
    let mut source =
        MicrophoneSource::with(open, grace, STALL, move || pause.load(Ordering::Acquire)).unwrap();
    source.stream_started();
    wait_for("open", || log.lock().unwrap().len() == 1);
    paused.store(true, Ordering::Release);
    let ring = Arc::clone(&rings.lock().unwrap()[0]);
    ring.publish(&frames(0, 150)); // recorded during the grace, while paused
    wait_for("close while paused", || log.lock().unwrap().len() == 2);
    paused.store(false, Ordering::Release);
    let mut out = vec![0; 10 * MS];
    assert_eq!(
        read(&mut source, &mut out),
        0,
        "Windows' first read after resuming got audio recorded while it was paused"
    );
}

#[test]
fn an_input_whose_callbacks_stop_after_it_delivered_is_reopened() {
    let log = Arc::new(Mutex::new(Vec::new()));
    let stall = Duration::from_millis(300);
    let mut source =
        MicrophoneSource::with(logging_opener(&log), STOP_GRACE, stall, || false).unwrap();
    source.stream_started();
    wait_for("open", || log.lock().unwrap().len() == 1);
    // A queue that has not delivered yet is left open, so a silent input never loops.
    thread::sleep(stall * 3);
    assert_eq!(*log.lock().unwrap(), ["open"]);
    // It delivers, then its callbacks stop (coreaudiod restarted, say).
    source.ring.publish(&frames(0, 10));
    wait_for("the reopen", || log.lock().unwrap().len() == 3);
    assert_eq!(*log.lock().unwrap(), ["open", "close", "open"]);
    assert_eq!(
        *source.notices.lock().unwrap(),
        ["HDA capture: the Mac microphone stopped delivering audio; BridgeVM opened it again"]
    );
    thread::sleep(stall * 3);
    assert_eq!(
        log.lock().unwrap().len(),
        3,
        "the new queue has not delivered yet"
    );
    // A queue that keeps delivering stays open.
    for first in 0..9 {
        source.ring.publish(&frames(first * 480, 10));
        thread::sleep(stall / 3);
    }
    assert_eq!(log.lock().unwrap().len(), 3);
    drop(source);
    assert_eq!(*log.lock().unwrap(), ["open", "close", "open", "close"]);
}

#[test]
fn a_default_input_change_during_capture_reopens_the_input_and_keeps_the_buffered_audio() {
    let log = Arc::new(Mutex::new(Vec::new()));
    let mut source = MicrophoneSource::new(logging_opener(&log), STOP_GRACE).unwrap();
    source.stream_started();
    wait_for("open", || log.lock().unwrap().len() == 1);
    source.ring.publish(&frames(0, 40));
    let mut out = vec![0u8; 20 * MS];
    assert_eq!(read(&mut source, &mut out), 20 * MS);
    source.input_changed()();
    wait_for("the reopen", || log.lock().unwrap().len() == 3);
    assert_eq!(*log.lock().unwrap(), ["open", "close", "open"]);
    // The 20 ms already published is still read, below the prime level: the
    // ring and the primed state carried over.
    assert_eq!(read(&mut source, &mut out), 20 * MS);
    assert_eq!(out, frames(960, 20));
    drop(source);
    assert_eq!(*log.lock().unwrap(), ["open", "close", "open", "close"]);
}

#[test]
fn a_default_input_change_while_the_guest_is_idle_opens_nothing() {
    let log = Arc::new(Mutex::new(Vec::new()));
    let mut source = MicrophoneSource::new(logging_opener(&log), Duration::from_secs(60)).unwrap();
    let change = source.input_changed();
    change();
    thread::sleep(Duration::from_millis(50));
    assert!(log.lock().unwrap().is_empty(), "opened without a capture");
    // Within the grace the old input's queue closes at once, and nothing opens
    // until the guest captures again.
    source.stream_started();
    wait_for("open", || log.lock().unwrap().len() == 1);
    source.stream_stopped();
    change();
    wait_for("close", || log.lock().unwrap().len() == 2);
    thread::sleep(Duration::from_millis(50));
    assert_eq!(*log.lock().unwrap(), ["open", "close"]);
}

#[test]
fn a_burst_of_default_input_changes_reopens_once() {
    let log = Arc::new(Mutex::new(Vec::new()));
    let gate = Arc::new(Mutex::new(()));
    let open = gated(logging_opener(&log), &gate);
    let mut source = MicrophoneSource::new(open, STOP_GRACE).unwrap();
    let change = source.input_changed();
    // Both changes arrive while the supervisor is still opening the first queue.
    let held = gate.lock().unwrap();
    source.stream_started();
    wait_for("open", || log.lock().unwrap().len() == 1);
    change();
    change();
    drop(held);
    wait_for("the reopen", || log.lock().unwrap().len() == 3);
    thread::sleep(Duration::from_millis(50));
    assert_eq!(*log.lock().unwrap(), ["open", "close", "open"]);
}

#[test]
fn the_guest_reads_after_priming_and_its_delay_stays_bounded() {
    let open: OpenInput = Box::new(|_ring| Ok(Box::new(()) as RunningInput));
    let mut source = MicrophoneSource::new(open, STOP_GRACE).unwrap();
    source.stream_started();
    let mut out = vec![0u8; 5 * MS];
    source.ring.publish(&frames(0, 20));
    assert_eq!(
        read(&mut source, &mut out),
        0,
        "20 ms is below the prime level"
    );
    source.ring.publish(&frames(960, 20));
    assert_eq!(read(&mut source, &mut out), 5 * MS);
    assert_eq!(out, frames(0, 5));
    // The ring runs dry: silence fills the rest and the next read primes again.
    let mut long = vec![0u8; 100 * MS];
    assert_eq!(read(&mut source, &mut long), 35 * MS);
    assert_eq!(&long[..35 * MS], &frames(240, 35)[..]);
    source.ring.publish(&frames(1_920, 10));
    assert_eq!(read(&mut source, &mut out), 0);
    // 160 ms buffered: the oldest goes, down to the newest 30 ms.
    source.ring.publish(&frames(2_400, 150));
    assert_eq!(read(&mut source, &mut out), 5 * MS);
    assert_eq!(out, frames(9_600 - 30 * 48, 5));
    // Another format reads silence; a new capture stream starts from an empty ring.
    assert_eq!(source.read_pcm(&mut out, 44_100, 2, 16), 0);
    source.stream_stopped();
    source.stream_started();
    source.ring.publish(&frames(0, 20));
    assert_eq!(read(&mut source, &mut out), 0);
}

#[test]
fn an_input_that_cannot_open_prints_one_line_and_the_guest_records_silence() {
    let opens = Arc::new(Mutex::new(0));
    let counter = Arc::clone(&opens);
    let open: OpenInput = Box::new(move |_ring| {
        *counter.lock().unwrap() += 1;
        Err("AudioQueueNewInput failed with OSStatus -50 (0xffffffce)".into())
    });
    let mut source = MicrophoneSource::new(open, STOP_GRACE).unwrap();
    source.stream_started();
    wait_for("the notice", || !source.notices.lock().unwrap().is_empty());
    assert_eq!(
        *source.notices.lock().unwrap(),
        [
            "HDA capture: the Mac microphone did not start (AudioQueueNewInput failed with \
          OSStatus -50 (0xffffffce)); the guest microphone records silence until it does"
        ]
    );
    let mut out = [0u8; 5 * MS];
    assert_eq!(read(&mut source, &mut out), 0);
    assert!(
        source.notices.lock().unwrap().is_empty(),
        "the guest read printed it"
    );
    // It is not tried again in a tight loop.
    thread::sleep(Duration::from_millis(50));
    assert_eq!(*opens.lock().unwrap(), 1);
}

#[test]
fn a_microphone_that_opens_on_a_later_recording_says_so() {
    let opens = Arc::new(Mutex::new(0));
    let counter = Arc::clone(&opens);
    let open: OpenInput = Box::new(move |_ring| {
        let mut count = counter.lock().unwrap();
        *count += 1;
        if *count == 1 {
            return Err("AudioQueueNewInput failed with OSStatus -50 (0xffffffce)".into());
        }
        Ok(Box::new(()) as RunningInput)
    });
    let mut source = MicrophoneSource::new(open, Duration::ZERO).unwrap();
    source.stream_started();
    wait_for("the failure", || !source.notices.lock().unwrap().is_empty());
    source.notices.lock().unwrap().clear();
    source.stream_stopped();
    thread::sleep(Duration::from_millis(20));
    // The next recording opens it: the app's "didn't start" notice must not stay.
    source.stream_started();
    wait_for("the second open", || *opens.lock().unwrap() == 2);
    wait_for("the notice", || !source.notices.lock().unwrap().is_empty());
    assert_eq!(
        *source.notices.lock().unwrap(),
        ["HDA capture: the Mac microphone is on again"]
    );
    // A third recording that opens again says nothing more.
    source.stream_stopped();
    thread::sleep(Duration::from_millis(20));
    source.stream_started();
    wait_for("the third open", || *opens.lock().unwrap() == 3);
    thread::sleep(Duration::from_millis(20));
    assert_eq!(source.notices.lock().unwrap().len(), 1);
}

#[test]
fn a_new_default_input_that_opens_after_a_failure_says_so() {
    let opens = Arc::new(Mutex::new(0));
    let counter = Arc::clone(&opens);
    let open: OpenInput = Box::new(move |_ring| {
        let mut count = counter.lock().unwrap();
        *count += 1;
        if *count == 1 {
            return Err("AudioQueueNewInput failed with OSStatus -50 (0xffffffce)".into());
        }
        Ok(Box::new(()) as RunningInput)
    });
    let mut source = MicrophoneSource::new(open, STOP_GRACE).unwrap();
    source.stream_started();
    wait_for("the failure", || !source.notices.lock().unwrap().is_empty());
    source.notices.lock().unwrap().clear();
    // The user plugs in another microphone while Windows records: the app's notice must go.
    source.input_changed()();
    wait_for("the second open", || *opens.lock().unwrap() == 2);
    wait_for("the notice", || !source.notices.lock().unwrap().is_empty());
    assert_eq!(
        *source.notices.lock().unwrap(),
        ["HDA capture: the Mac microphone is on again"]
    );
}

/// coreaudiod restarts, or AirPods are still connecting: the first try to open it again fails.
/// Windows records for the whole call, so nothing else would open it.
#[test]
fn a_microphone_that_cannot_reopen_is_tried_again_while_the_guest_records() {
    let opens = Arc::new(Mutex::new(0));
    let counter = Arc::clone(&opens);
    let open: OpenInput = Box::new(move |_ring| {
        let mut count = counter.lock().unwrap();
        *count += 1;
        match *count {
            2 | 3 => Err("AudioQueueStart failed with OSStatus -66681 (0xfffefb87)".into()),
            _ => Ok(Box::new(()) as RunningInput),
        }
    });
    let retry = Duration::from_millis(100);
    let mut source = MicrophoneSource::with(open, STOP_GRACE, retry, || false).unwrap();
    source.stream_started();
    wait_for("open", || *opens.lock().unwrap() == 1);
    let changed = Instant::now();
    source.input_changed()();
    wait_for("the open that works", || *opens.lock().unwrap() == 4);
    assert!(changed.elapsed() >= retry * 2, "spaced out");
    wait_for("both notices", || source.notices.lock().unwrap().len() == 2);
    let notices = source.notices.lock().unwrap().clone();
    assert!(notices[0].starts_with("HDA capture: the Mac microphone did not start"));
    assert_eq!(notices[1], "HDA capture: the Mac microphone is on again");
}

/// The same when the Mac's input changes during the pause, which closes the queue early.
#[test]
fn audio_recorded_in_a_pause_is_not_read_after_an_input_change_either() {
    let log = Arc::new(Mutex::new(Vec::new()));
    let paused = Arc::new(AtomicBool::new(false));
    let pause = Arc::clone(&paused);
    let is_paused = move || pause.load(Ordering::Acquire);
    let mut source =
        MicrophoneSource::with(logging_opener(&log), STOP_GRACE, STALL, is_paused).unwrap();
    source.stream_started();
    wait_for("open", || log.lock().unwrap().len() == 1);
    paused.store(true, Ordering::Release);
    source.ring.publish(&frames(0, 100));
    source.input_changed()();
    wait_for("close", || log.lock().unwrap().len() == 2);
    thread::sleep(PAUSE_POLL * 2);
    paused.store(false, Ordering::Release);
    assert_eq!(read(&mut source, &mut vec![0; 10 * MS]), 0);
}
