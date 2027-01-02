//! The tick's thread, lock discipline and lifetime: it parks without a running
//! stream, sleeps while the VM is paused, never waits for or holds the platform lock while it sends, never
//! asks a vCPU to exit, spans reboot generations, and is joined before guest
//! RAM is unmapped.

use super::fixture::{ack, guest_ram, hda_platform, program, run_stream, Guest, HDA_MSI};
use super::fixture::{BYTES_PER_MS, PERIOD, RUN_IOCE};
use super::*;
use crate::pause_gate::{Host, PauseOutcome};
use bridgevm_hvf::dtb::VirtFdtConfig;
use bridgevm_hvf::hda::REG_SD_CTL;
use bridgevm_hvf::platform_virt::FlatGuestRam;
use std::sync::atomic::AtomicU64;
use std::sync::mpsc;

/// What a port on the shared machine saw, read while the tick thread owns it.
#[derive(Default)]
struct Seen {
    attempts: AtomicU64,
    /// Lock attempts made while the stream was stopped.
    stopped_attempts: AtomicU64,
    sends: AtomicU64,
    /// Sends that found the platform locked.
    locked_sends: AtomicU64,
    released: AtomicBool,
    /// Attempts made without realtime scheduling.
    ordinary_attempts: AtomicU64,
}

impl Seen {
    fn attempts(&self) -> u64 {
        self.attempts.load(SeqCst)
    }

    /// Wait until no tick has tried the lock for a while: the thread parked.
    fn settled(&self) -> u64 {
        let deadline = Instant::now() + Duration::from_secs(10);
        loop {
            let before = self.attempts();
            thread::sleep(TICK_INTERVAL * 10);
            if self.attempts() == before {
                return before;
            }
            assert!(Instant::now() < deadline, "the tick never parked");
        }
    }
}

/// The tick thread's port on the shared machine, with its own view of guest
/// RAM; dropping it, as the thread ends, is the join the probe relies on.
struct Watched {
    platform: Arc<Mutex<VirtPlatform>>,
    mem: FlatGuestRam,
    activity: Arc<HdaStreamActivity>,
    seen: Arc<Seen>,
}

impl TickPort for Watched {
    fn service(&mut self, now: Instant) -> Service {
        self.seen.attempts.fetch_add(1, SeqCst);
        if !followup_timer::on_realtime_thread() {
            self.seen.ordinary_attempts.fetch_add(1, SeqCst);
        }
        if !self.activity.running() {
            self.seen.stopped_attempts.fetch_add(1, SeqCst);
        }
        service_once(&self.platform, &PlatformHolds::new(), &mut self.mem, now)
    }

    fn send(&mut self, message: MsixMessage) -> HvReturn {
        assert_eq!(message, HDA_MSI);
        self.seen.sends.fetch_add(1, SeqCst);
        // From the tick's own thread: this fails if the tick still held it.
        match self.platform.try_lock() {
            Ok(mut platform) => ack(&mut platform, &mut self.mem),
            Err(_) => {
                self.seen.locked_sends.fetch_add(1, SeqCst);
            }
        }
        0
    }
}

impl Drop for Watched {
    fn drop(&mut self) {
        self.seen.released.store(true, SeqCst);
    }
}

fn watched_tick(platform: &Arc<Mutex<VirtPlatform>>) -> (HdaServiceTick, Arc<Seen>) {
    static NEVER_PAUSED: PauseGate = PauseGate::new();
    watched_tick_on(platform, &NEVER_PAUSED)
}

fn watched_tick_on(
    platform: &Arc<Mutex<VirtPlatform>>,
    pause: &'static PauseGate,
) -> (HdaServiceTick, Arc<Seen>) {
    let seen = Arc::new(Seen::default());
    let activity = platform.lock().unwrap().hda_stream_activity().unwrap();
    let (owner, watched) = (Arc::clone(platform), Arc::clone(&seen));
    let tick = HdaServiceTick::start_with(platform, TICK_INTERVAL, pause, move || Watched {
        platform: owner,
        mem: guest_ram(),
        activity,
        seen: watched,
    });
    assert!(tick.handle.is_some());
    (tick, seen)
}

fn wait_for(what: &str, mut done: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(10);
    while !done() {
        assert!(Instant::now() < deadline, "timed out waiting for {what}");
        thread::sleep(Duration::from_millis(1));
    }
}

#[test]
fn hda_tick_one_frame_before_the_interrupt_finishes_on_a_short_retry() {
    let start = Instant::now();
    let mut guest = Guest::new(start);
    guest.write(REG_SD_CTL, 1, RUN_IOCE);
    let gate = Mutex::new(());
    assert!(!tick_once(&mut guest, &gate, start).unwrap());
    assert!(!tick_once(&mut guest, &gate, start + TICK_INTERVAL).unwrap());
    // One 48 kHz frame is still due. Do not advance guest time or signal early.
    let early = start + PERIOD - Duration::from_micros(9);
    assert!(tick_once(&mut guest, &gate, early).unwrap());
    assert!(guest.msis.is_empty());
    assert_eq!(guest.played.load(SeqCst), 10 * BYTES_PER_MS - 4);
    let retry = early + Duration::from_micros(250);
    assert!(!tick_once(&mut guest, &gate, retry).unwrap());
    assert_eq!(guest.msis, [retry]);
    assert!(!tick_once(&mut guest, &gate, start + PERIOD + TICK_INTERVAL).unwrap());
    assert_eq!(guest.msis, [retry]);
    assert_eq!(guest.played.load(SeqCst), 15 * BYTES_PER_MS);
}

#[test]
fn hda_tick_reports_a_busy_platform_for_one_early_retry() {
    let start = Instant::now();
    let mut guest = Guest::new(start);
    guest.write(REG_SD_CTL, 1, RUN_IOCE);
    let gate = Mutex::new(());
    tick_once(&mut guest, &gate, start).unwrap();
    tick_once(&mut guest, &gate, start + TICK_INTERVAL).unwrap();
    // A vCPU holds the platform while the next tick comes due.
    let (vcpu, (held_tx, held_rx)) = (Arc::clone(&guest.platform), mpsc::channel());
    let (release_tx, release_rx) = mpsc::channel::<()>();
    let holder = thread::spawn(move || {
        let _platform = vcpu.lock().unwrap();
        held_tx.send(()).unwrap();
        release_rx.recv().unwrap();
    });
    held_rx.recv().unwrap();
    let (done_tx, done_rx) = mpsc::channel();
    let ticker = thread::spawn(move || {
        let result = tick_once(&mut guest, &gate, start + PERIOD);
        done_tx.send(()).unwrap();
        (guest, gate, result)
    });
    let returned = done_rx.recv_timeout(Duration::from_secs(10));
    release_tx.send(()).unwrap();
    holder.join().unwrap();
    returned.expect("the tick waited for the vCPU's lock");
    let (mut guest, gate, result) = ticker.join().unwrap();
    assert_eq!(result, Ok(true));
    assert_eq!(guest.played.load(SeqCst), 5 * BYTES_PER_MS);
    let retry = start + PERIOD + Duration::from_micros(250);
    assert!(!tick_once(&mut guest, &gate, retry).unwrap());
    assert_eq!(guest.msis, [retry]);
    tick_once(&mut guest, &gate, start + PERIOD + TICK_INTERVAL).unwrap();
    assert_eq!(guest.played.load(SeqCst), 15 * BYTES_PER_MS);
    assert_eq!(
        guest.msis,
        [retry],
        "the regular tick must not duplicate the MSI"
    );
}

#[test]
fn hda_tick_is_parked_without_running_stream() {
    let (platform, _) = hda_platform();
    let (tick, seen) = watched_tick(&platform);
    thread::sleep(TICK_INTERVAL * 20);
    assert_eq!(seen.attempts(), 0, "no lock attempt before RUN");
    run_stream(&platform, true);
    wait_for("ticks while the stream runs", || seen.attempts() >= 5);
    let ordinary = seen.ordinary_attempts.load(SeqCst);
    assert_eq!(
        ordinary, 0,
        "a loaded or throttled Mac wakes an ordinary thread late"
    );
    run_stream(&platform, false);
    let parked = seen.settled();
    thread::sleep(TICK_INTERVAL * 20);
    assert_eq!(seen.attempts(), parked, "parked again once RUN cleared");
    let stopped = seen.stopped_attempts.load(SeqCst);
    assert!(
        stopped <= 1,
        "only a tick already past its check: {stopped}"
    );
    drop(tick);
}

/// Each timer wake makes one attempt here: unlike the probe's pause, the test
/// does not hold `quiesce()`, which would hide the wakes.
#[test]
fn hda_tick_sleeps_while_the_vm_is_paused() {
    static PAUSE: PauseGate = PauseGate::new();
    let pause = || assert!(matches!(PAUSE.pause(|| {}, &Host), PauseOutcome::Paused));
    let (platform, _) = hda_platform();
    // Count regular wakes only. Real DMA can request a short retry just before
    // each interrupt, so counting its service calls would look like catch-up.
    struct Clock(Arc<AtomicU64>);
    impl TickPort for Clock {
        fn service(&mut self, _: Instant) -> Service {
            self.0.fetch_add(1, SeqCst);
            Service::Polled(None)
        }

        fn send(&mut self, _: MsixMessage) -> HvReturn {
            unreachable!()
        }
    }
    let count = Arc::new(AtomicU64::new(0));
    let clock = Clock(Arc::clone(&count));
    let _tick = HdaServiceTick::start_with(&platform, TICK_INTERVAL, &PAUSE, move || clock);
    let attempts = || count.load(SeqCst);
    run_stream(&platform, true);
    wait_for("ticks while the stream runs", || attempts() >= 5);
    pause();
    // A tick already past its check finishes.
    thread::sleep(TICK_INTERVAL * 10);
    let before = attempts();
    thread::sleep(TICK_INTERVAL * 100);
    let wakes = attempts() - before;
    println!("wakes in a 500 ms pause: {wakes}");
    assert_eq!(wakes, 0, "the paused tick kept waking");

    let resumed = Instant::now();
    PAUSE.resume(&Host).unwrap();
    // Without a sleep, which would hide how soon the tick came.
    while attempts() == before {
        let waited = resumed.elapsed();
        assert!(waited < Duration::from_secs(10), "no tick after resume");
        thread::yield_now();
    }
    println!("first tick seen {:?} after resume", resumed.elapsed());
    thread::sleep(TICK_INTERVAL * 10);
    let ticks = attempts() - before;
    let due = (resumed.elapsed().as_micros() / TICK_INTERVAL.as_micros()) as u64;
    println!("{ticks} ticks since resume, {due} intervals");
    assert!(
        ticks <= due + 2,
        "the pause was caught up: {ticks} ticks in {due} intervals"
    );
}

#[test]
fn dropping_the_hda_tick_while_paused_joins_it() {
    static PAUSE: PauseGate = PauseGate::new();
    let (platform, _) = hda_platform();
    let (tick, seen) = watched_tick_on(&platform, &PAUSE);
    run_stream(&platform, true);
    wait_for("ticks while the stream runs", || seen.attempts() >= 5);
    assert!(matches!(PAUSE.pause(|| {}, &Host), PauseOutcome::Paused));
    seen.settled();
    let (joined_tx, joined_rx) = mpsc::channel();
    let dropped = Instant::now();
    thread::spawn(move || {
        drop(tick);
        joined_tx.send(()).unwrap();
    });
    joined_rx
        .recv_timeout(Duration::from_secs(10))
        .expect("the paused tick never joined");
    println!("joined {:?} after the drop", dropped.elapsed());
    assert!(seen.released.load(SeqCst));
    assert!(PAUSE.paused(), "still paused, as after a suspend");
}

#[test]
fn no_hda_means_no_tick_and_a_failed_send_ends_it() {
    let never = || -> Guest { unreachable!("no port without a tick") };
    let plain = Mutex::new(VirtPlatform::new(VirtFdtConfig::default()));
    let tick = HdaServiceTick::start_with(&plain, TICK_INTERVAL, &GATE, never);
    assert!(tick.handle.is_none(), "no HDA, nothing to service");
    // Each IOC's message is sent, and a failure ends the tick.
    let (platform, _) = hda_platform();
    let (tick, seen) = watched_tick(&platform);
    run_stream(&platform, true);
    wait_for("MSIs through the provider", || seen.sends.load(SeqCst) >= 3);
    drop(tick);
    let locked = seen.locked_sends.load(SeqCst);
    assert_eq!(locked, 0, "a send found the lock held");
    let start = Instant::now();
    let mut guest = Guest::new(start);
    guest.write(REG_SD_CTL, 1, RUN_IOCE);
    struct Failing(Guest);
    impl TickPort for Failing {
        fn service(&mut self, now: Instant) -> Service {
            self.0.service(now)
        }
        fn send(&mut self, _message: MsixMessage) -> HvReturn {
            0xfae9_4001_u32 as HvReturn
        }
    }
    let (gate, mut failing) = (Mutex::new(()), Failing(guest));
    assert!(tick_once(&mut failing, &gate, start).is_ok());
    assert!(tick_once(&mut failing, &gate, start + PERIOD).is_err());
}

#[test]
fn hda_tick_lifecycle_spans_reboot_generations_and_joins_before_unmap() {
    let (platform, _) = hda_platform();
    let activity = platform.lock().unwrap().hda_stream_activity().unwrap();
    let (tick, seen) = watched_tick(&platform);
    run_stream(&platform, true);
    wait_for("generation 1 ticks", || seen.attempts() >= 3);
    // SYSTEM_RESET: the reboot arm quiesces the tick across the resets.
    {
        let _quiesced = tick.quiesce();
        let frozen = seen.attempts();
        thread::sleep(TICK_INTERVAL * 10);
        assert_eq!(seen.attempts(), frozen, "quiesced: no poll, no MSI");
        platform.lock().unwrap().reset().unwrap();
    }
    assert!(!activity.running());
    let parked = seen.settled();
    // Generation 2's guest programs and runs the stream: the same tick wakes.
    program(&mut platform.lock().unwrap());
    run_stream(&platform, true);
    wait_for("generation 2 ticks", || seen.attempts() >= parked + 3);
    let now = platform.lock().unwrap().hda_stream_activity().unwrap();
    assert!(Arc::ptr_eq(&activity, &now));
    drop(tick);
    assert!(
        seen.released.load(SeqCst),
        "the drop joined it and its RAM view"
    );
    let after = seen.attempts();
    thread::sleep(TICK_INTERVAL * 10);
    assert_eq!(
        seen.attempts(),
        after,
        "joined: no poll with the stream running"
    );
    assert!(activity.running());
}

#[test]
fn a_quiesced_tick_neither_polls_nor_sends_and_loses_no_time() {
    let start = Instant::now();
    let mut guest = Guest::new(start);
    guest.write(REG_SD_CTL, 1, RUN_IOCE);
    let gate = Mutex::new(());
    tick_once(&mut guest, &gate, start).unwrap();
    {
        let _reset = gate.lock().unwrap();
        for tick in 1..=4 {
            let now = start + TICK_INTERVAL * tick;
            assert!(
                !tick_once(&mut guest, &gate, now).unwrap(),
                "no retry during reset"
            );
        }
    }
    assert_eq!((guest.played.load(SeqCst), guest.msis.len()), (0, 0));
    tick_once(&mut guest, &gate, start + TICK_INTERVAL * 5).unwrap();
    assert_eq!(guest.played.load(SeqCst), 25 * BYTES_PER_MS);
    assert_eq!(guest.msis.len(), 1);
}

#[test]
fn vcpu_exits_and_the_tick_never_deadlock_or_duplicate_msis() {
    let (platform, _) = hda_platform();
    let (tick, seen) = watched_tick(&platform);
    run_stream(&platform, true);
    let (exit_msis, (done_tx, done_rx)) = (Arc::new(AtomicU64::new(0)), mpsc::channel());
    let vcpus: Vec<_> = (0..2u64)
        .map(|cpu| {
            let (platform, exit_msis, done) = (
                Arc::clone(&platform),
                Arc::clone(&exit_msis),
                done_tx.clone(),
            );
            thread::spawn(move || {
                let (mut mem, until) = (guest_ram(), Instant::now() + Duration::from_millis(300));
                while Instant::now() < until {
                    let mut platform = platform.lock().unwrap();
                    platform.set_host_now(Instant::now());
                    platform.poll_hda(&mut mem);
                    let taken = platform.take_pending_msix().len() as u64;
                    exit_msis.fetch_add(taken, SeqCst);
                    ack(&mut platform, &mut mem);
                    // A long platform section now and then, as an MMIO exit has.
                    let hold = Instant::now() + Duration::from_micros(200 * (cpu + 1));
                    while Instant::now() < hold {}
                    drop(platform);
                    thread::sleep(Duration::from_micros(300));
                }
                done.send(()).unwrap();
            })
        })
        .collect();
    for _ in &vcpus {
        done_rx
            .recv_timeout(Duration::from_secs(30))
            .expect("a vCPU deadlocked");
    }
    let (joined_tx, joined_rx) = mpsc::channel();
    thread::spawn(move || {
        drop(tick);
        joined_tx.send(()).unwrap();
    });
    joined_rx
        .recv_timeout(Duration::from_secs(30))
        .expect("the tick never joined");
    for vcpu in vcpus {
        vcpu.join().unwrap();
    }
    assert!(seen.attempts() > 0);
    // Every MSI the controller emitted reached exactly one sender.
    let emitted = platform.lock().unwrap().hda_poll_record().unwrap();
    let sent = exit_msis.load(SeqCst) + seen.sends.load(SeqCst);
    assert!(
        emitted.ends_with(&format!(" msis_sent={sent}")),
        "{emitted} vs {sent}"
    );
}
