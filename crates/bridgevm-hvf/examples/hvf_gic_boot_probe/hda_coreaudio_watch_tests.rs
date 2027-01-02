use super::*;

const MS: Duration = Duration::from_millis(1);

#[test]
fn a_quiet_queue_pauses_once_and_the_next_write_starts_it() {
    let t0 = Instant::now();
    let mut watch = QueueWatch::new(0, t0);
    let half = IDLE_PAUSE / 2;
    assert_eq!(watch.step(1, t0 + half), None, "already playing");
    let quiet = t0 + half + IDLE_PAUSE;
    assert_eq!(watch.step(1, quiet - MS), None, "a write restarts the wait");
    assert_eq!(watch.sleep(quiet - MS), Some(MS));
    assert_eq!(watch.step(1, quiet), Some(Step::Pause));
    assert_eq!(watch.step(1, quiet + 10 * IDLE_PAUSE), None, "paused once");
    assert_eq!(watch.sleep(quiet), None, "a write wakes it");
    assert_eq!(watch.step(2, quiet + 10 * IDLE_PAUSE), Some(Step::Start));
    assert_eq!(watch.step(2, quiet + 10 * IDLE_PAUSE), None);
}

#[test]
fn a_queue_that_should_play_and_does_not_is_silent() {
    let t0 = Instant::now();
    let mut watch = QueueWatch::new(0, t0);
    let at = |ms| t0 + ms * MS;
    let silent = |watch: &QueueWatch, now, last, running| watch.silent(now, last, || running);
    // It reports that it stopped, once it had time to start.
    assert!(!silent(&watch, at(499), None, false));
    assert!(silent(&watch, at(500), None, false));
    // Its callbacks stopped although it reports running.
    assert!(!silent(&watch, at(3_000), Some(at(2_990)), true));
    assert!(silent(&watch, at(4_990), Some(at(2_990)), true));
    // Nothing since this start: a new queue is not replaced again and again.
    assert!(!silent(&watch, at(60_000), None, true));
    watch.note_replaced(at(60_000));
    assert!(!silent(&watch, at(62_100), Some(at(59_990)), true));
    // A paused queue is not asked.
    assert_eq!(watch.step(0, at(63_000)), Some(Step::Pause));
    watch.note_replaced(at(63_000));
    assert!(!silent(&watch, at(90_000), None, false));
}

#[test]
fn a_write_racing_the_pause_is_seen_by_the_supervisor_or_wakes_it() {
    let control = OutputControl::default();
    control.register_supervisor(std::thread::current());
    // The supervisor decided to pause on this count...
    let seen = control.writes();
    // ...and a write lands before it publishes the pause: its next read sees it.
    control.note_pcm();
    control.set_paused(true);
    assert_ne!(control.writes(), seen);
    // A write after the pause leaves an unpark token, so park returns at once.
    control.note_pcm();
    let parked = Instant::now();
    std::thread::park_timeout(Duration::from_secs(5));
    assert!(
        parked.elapsed() < Duration::from_secs(4),
        "the write woke it"
    );
}

#[test]
fn supervisor_lines_reach_the_producer_once_in_order_and_bounded() {
    let control = OutputControl::default();
    assert!(control.take_notices().is_empty(), "nothing waits");
    control.notice("first".into());
    control.notice("second".into());
    assert_eq!(control.take_notices(), ["first", "second"]);
    assert!(control.take_notices().is_empty(), "each line once");
    for n in 0..2 * MAX_NOTICES {
        control.notice(n.to_string());
    }
    let newest: Vec<_> = (MAX_NOTICES..2 * MAX_NOTICES)
        .map(|n| n.to_string())
        .collect();
    assert_eq!(control.take_notices(), newest, "the oldest lines go");
    assert!(control.take_notices().is_empty(), "each line once");
}

#[test]
fn the_latest_output_status_survives_an_overflow_while_the_guest_is_silent() {
    // The supervisor's lines (hda_coreaudio_output.rs).
    let moved = |n| {
        format!("HDA CoreAudio output: sound now plays on the Mac's current default output ({n})")
    };
    let not_open =
        "HDA CoreAudio output: the Mac's current default output did not open after a change";
    let enqueue = |n| format!("hda CoreAudio callback enqueue: osstatus={n}");
    let control = OutputControl::default();

    // The output moved more often than lines are kept, and then did not open.
    for n in 0..MAX_NOTICES {
        control.notice(moved(n));
    }
    control.notice(not_open.into());
    let lines = control.take_notices();
    assert_eq!(lines.last().unwrap(), not_open);
    assert_eq!(lines.len(), MAX_NOTICES);
    assert_eq!(lines[0], moved(1));

    // It opened again after as many failures.
    for _ in 0..MAX_NOTICES {
        control.notice(not_open.into());
    }
    control.notice(moved(0));
    let lines = control.take_notices();
    assert_eq!(lines.len(), MAX_NOTICES);
    assert_eq!(*lines.last().unwrap(), moved(0));

    // NOT_OPEN is said once, so later enqueue failures must not push it out.
    control.notice(moved(0));
    control.notice(not_open.into());
    for n in 0..2 * MAX_NOTICES {
        control.notice(enqueue(n));
    }
    let mut expected = vec![not_open.to_string()];
    expected.extend((MAX_NOTICES + 1..2 * MAX_NOTICES).map(enqueue));
    assert_eq!(control.take_notices(), expected);
    assert!(control.take_notices().is_empty(), "each line once");
}
