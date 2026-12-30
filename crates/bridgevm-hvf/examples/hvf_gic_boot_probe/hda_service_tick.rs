//! The host HDA service tick: guest audio DMA advances without vCPU exits.
//!
//! HDA playback DMA advances by the host time between polls of the controller,
//! and before this thread only a vCPU exit's drain polled it
//! (interrupt_delivery.rs). Exits come in bursts: T17 r92's stream ran
//! 5807 ms with 54 poll gaps of 20-50 ms, one of 50-100 ms and one of 216 ms
//! against Windows' 20 ms cyclic buffer, so the DMA re-read audio the guest had
//! not rewritten (30 repeat passes), the 100 ms cap dropped 116 ms, and IOCs
//! that one poll crossed shared one MSI (372 MSIs for 568 IOCs). This thread
//! polls the controller every 5 ms while a guest stream runs.
//!
//! - Parked otherwise: it sleeps on its park token until the controller's
//!   lock-free stream-activity flag rises with a stream's RUN (HdaStreamActivity),
//!   so a guest without a running stream costs no wakeup and no lock attempt.
//! - Asleep while the VM is paused: a paused guest cannot clear RUN, so the
//!   flag stays up. It waits on the pause gate, which wakes it on resume.
//! - A tick only `try_lock`s the platform. A vCPU can hold the lock just as
//!   Windows needs an interrupt. Try once more after 250 µs without moving the
//!   regular 5 ms deadline. There is no retry while the reset gate is held.
//!   The same short retry covers a tick up to 250 µs before a playback
//!   interrupt. Waiting another 5 ms can cost Windows half its next period.
//!   Under the lock it polls with the host time and takes only HDA's MSI
//!   (`VirtPlatform::poll_hda_taking_msi`); it releases the lock and only then
//!   sends that MSI, through the vCPU drains' `send_msix`.
//! - It never calls `hv_vcpus_exit` and holds no vCPU handle, so it adds no
//!   EXIT_CANCELED, each of which rolls the A1 swallow race (probe_runtime.rs).
//! - One per probe process, started outside the reboot loop beside
//!   RamfbDisplayThread and declared after the guest RAM backing. The probe
//!   drops it before the final report, so no tick runs during teardown, and
//!   unwinding joins it before RAM is unmapped. The reboot arm holds
//!   `quiesce()` across the GIC and platform resets, so an MSI taken in one
//!   boot generation never lands in the next.
//! - Deadline-paced like the ramfb exporter (a late tick resynchronises, it
//!   does not burst), on a realtime thread with a critical timer
//!   (followup_timer.rs). On a busy Mac a 5 ms wait at user-interactive QoS came
//!   22-30 ms late at p50 and up to 137 ms: past the playback reserve, and the
//!   DMA then replays Windows' 20 ms buffer to catch up.
//! - A failed MSI send ends the tick with one line; HDA then advances on vCPU
//!   exits as before, and their own failed delivery stops the run. As the
//!   thread ends it prints the `platform lock holds:` record, which charges
//!   each busy tick to the hold it found (platform_lock_holds.rs).

use std::sync::atomic::{AtomicBool, Ordering::SeqCst};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, TryLockError};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use bridgevm_hvf::fwcfg::GuestMemoryMut;
use bridgevm_hvf::hda::HdaStreamActivity;
use bridgevm_hvf::machine;
use bridgevm_hvf::msix::MsixMessage;

use crate::pause_gate::{PauseGate, GATE};
use crate::platform_lock_holds::{PlatformHolds, PLATFORM_HOLDS};
use crate::probe_runtime::input_control_wake::followup_timer::{self, FollowupTimer};
use crate::{send_msix, HvReturn, MappedRam, VirtPlatform};

/// Half the 10 ms period Windows programs, so each IOC gets its own MSI.
pub(crate) const TICK_INTERVAL: Duration = Duration::from_millis(5);
const RETRY_DELAY: Duration = Duration::from_micros(250);

/// What one tick found on the platform.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Service {
    /// A vCPU or a reset held the platform: skipped, no host time lost.
    Busy,
    /// Just short of a playback descriptor's interrupt.
    NearCompletion,
    /// Polled, with HDA's MSI when one became due.
    Polled(Option<MsixMessage>),
    /// A thread panicked holding the platform.
    Poisoned,
}

/// `try_lock` the platform, poll HDA at `now` taking only its MSI, unlock. A
/// busy platform is noted in `holds`, which charges it to the hold it found.
pub(crate) fn service_once(
    platform: &Mutex<VirtPlatform>,
    holds: &PlatformHolds,
    mem: &mut dyn GuestMemoryMut,
    now: Instant,
) -> Service {
    let mut platform = match platform.try_lock() {
        Ok(platform) => platform,
        Err(TryLockError::WouldBlock) => {
            holds.note_busy();
            return Service::Busy;
        }
        Err(TryLockError::Poisoned(_)) => return Service::Poisoned,
    };
    let message = platform.poll_hda_taking_msi(mem, now);
    if message.is_none() && platform.hda_playback_ioc_near(mem, RETRY_DELAY) {
        return Service::NearCompletion;
    }
    drop(platform);
    Service::Polled(message)
}

/// The platform and GIC side of a tick, injectable for tests.
pub(crate) trait TickPort {
    fn service(&mut self, now: Instant) -> Service;
    /// Send one MSI; 0 is success.
    fn send(&mut self, message: MsixMessage) -> HvReturn;
}

/// The probe's port: its platform, its guest RAM mapping, and the GIC.
struct ProbePort<M> {
    platform: Arc<Mutex<VirtPlatform>>,
    memory: M,
}

impl<M: GuestMemoryMut> TickPort for ProbePort<M> {
    fn service(&mut self, now: Instant) -> Service {
        service_once(&self.platform, &PLATFORM_HOLDS, &mut self.memory, now)
    }

    fn send(&mut self, message: MsixMessage) -> HvReturn {
        send_msix(message)
    }
}

/// One tick at `now`. The gate, held through the send, is what `quiesce()`
/// takes; the platform lock is held only inside `service`.
/// Returns true for a busy platform or an imminent playback interrupt.
pub(crate) fn tick_once(
    port: &mut impl TickPort,
    gate: &Mutex<()>,
    now: Instant,
) -> Result<bool, String> {
    let _gate = match gate.try_lock() {
        Ok(gate) => gate,
        Err(TryLockError::WouldBlock) => return Ok(false),
        Err(TryLockError::Poisoned(gate)) => gate.into_inner(),
    };
    match port.service(now) {
        Service::Busy | Service::NearCompletion => Ok(true),
        Service::Polled(None) => Ok(false),
        Service::Poisoned => Err("a poisoned platform lock".into()),
        Service::Polled(Some(message)) => match port.send(message) {
            0 => Ok(false),
            status => Err(format!("MSI send error {status:#x}")),
        },
    }
}

#[derive(Default)]
struct Shared {
    stop: AtomicBool,
    gate: Mutex<()>,
}

/// The probe's HDA service tick. Start it once per process, outside the reboot
/// loop, after guest RAM is mapped and before any vCPU runs; dropping it stops
/// and joins the thread, so declare it after the RAM backing.
pub struct HdaServiceTick {
    shared: Arc<Shared>,
    pause: &'static PauseGate,
    handle: Option<JoinHandle<()>>,
}

impl HdaServiceTick {
    /// `ram`/`len` are the live guest-RAM mapping at `machine::RAM_BASE`.
    pub fn start(platform: &Arc<Mutex<VirtPlatform>>, ram: *mut u8, len: usize) -> Self {
        let (ram, owner) = (ram as usize, Arc::clone(platform));
        Self::start_with(platform, TICK_INTERVAL, &GATE, move || ProbePort {
            platform: owner,
            memory: MappedRam {
                base: machine::RAM_BASE,
                ptr: ram as *mut u8,
                len,
            },
        })
    }

    pub(crate) fn start_with<P: TickPort>(
        platform: &Mutex<VirtPlatform>,
        interval: Duration,
        pause: &'static PauseGate,
        port: impl FnOnce() -> P + Send + 'static,
    ) -> Self {
        let activity = match platform.lock() {
            Ok(platform) => platform.hda_stream_activity(),
            Err(_) => {
                eprintln!("hda service tick: off, platform mutex poisoned");
                return Self::inert();
            }
        };
        let Some(activity) = activity else {
            return Self::inert();
        };
        Self::spawn(activity, interval, pause, port)
    }

    fn spawn<P: TickPort>(
        activity: Arc<HdaStreamActivity>,
        interval: Duration,
        pause: &'static PauseGate,
        port: impl FnOnce() -> P + Send + 'static,
    ) -> Self {
        let shared = Arc::new(Shared::default());
        let thread_shared = Arc::clone(&shared);
        let spawned = thread::Builder::new()
            .name("hda-service-tick".into())
            .spawn(move || {
                if !activity.register_current_thread() {
                    eprintln!("hda service tick: not started, another thread waits on HDA");
                    return;
                }
                let timer = match FollowupTimer::new() {
                    Ok(timer) => timer,
                    Err(error) => {
                        eprintln!("hda service tick: not started, no timer: {error}");
                        return;
                    }
                };
                followup_timer::run_on_time();
                println!(
                    "hda service tick: started interval_ms={}",
                    interval.as_millis()
                );
                run(port(), &activity, &thread_shared, pause, interval, &timer);
                println!("{}", PLATFORM_HOLDS.record());
            });
        match spawned {
            Ok(handle) => Self {
                shared,
                pause,
                handle: Some(handle),
            },
            Err(error) => {
                eprintln!("hda service tick: thread not started: {error}");
                Self::inert()
            }
        }
    }

    fn inert() -> Self {
        Self {
            shared: Arc::default(),
            pause: &GATE,
            handle: None,
        }
    }

    /// Hold across a guest reset: no tick polls HDA or sends an MSI until the
    /// guard drops, and a tick in progress finishes first.
    pub fn quiesce(&self) -> MutexGuard<'_, ()> {
        self.shared
            .gate
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
    }
}

impl Drop for HdaServiceTick {
    fn drop(&mut self) {
        self.shared.stop.store(true, SeqCst);
        if let Some(handle) = self.handle.take() {
            handle.thread().unpark();
            self.pause.wake_waiters();
            if handle.join().is_err() {
                eprintln!("hda service tick: thread panicked; HDA polls fall back to vCPU exits");
            }
        }
    }
}

/// Park while the stream is stopped; tick every `interval` while it runs and
/// the VM is not paused.
fn run(
    mut port: impl TickPort,
    activity: &HdaStreamActivity,
    shared: &Shared,
    pause: &PauseGate,
    interval: Duration,
    timer: &FollowupTimer,
) {
    loop {
        while !activity.running() {
            if shared.stop.load(SeqCst) {
                return;
            }
            thread::park();
        }
        let mut next = Instant::now() + interval;
        let mut retry = None;
        loop {
            let due = retry.take().unwrap_or(next);
            timer.wake_by(due);
            timer.wait();
            if pause.wait_while_paused(&shared.stop) {
                // One tick now, then paced from here: the pause is not caught up.
                next = Instant::now();
            }
            if shared.stop.load(SeqCst) {
                return;
            }
            if !activity.running() {
                break;
            }
            let follow_up = match tick_once(&mut port, &shared.gate, Instant::now()) {
                Ok(follow_up) => follow_up,
                Err(halt) => {
                    eprintln!(
                        "hda service tick: ended by {halt}; HDA polls fall back to vCPU exits"
                    );
                    return;
                }
            };
            let now = Instant::now();
            if due == next || now >= next {
                next = (next + interval).max(now);
                let soon = now + RETRY_DELAY;
                if follow_up && soon < next {
                    retry = Some(soon);
                }
            }
        }
    }
}

#[cfg(test)]
#[path = "hda_service_tick_fixture.rs"]
mod fixture;
#[cfg(test)]
#[path = "hda_service_tick_replay_tests.rs"]
mod replay_tests;
#[cfg(test)]
#[path = "hda_service_tick_tests.rs"]
mod tests;
