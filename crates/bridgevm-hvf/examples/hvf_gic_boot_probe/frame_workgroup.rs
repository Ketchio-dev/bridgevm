//! While a 3D guest draws a stream of frames, the vCPU and GPU queue threads share one work
//! interval at the display refresh.
//!
//! macOS keeps light, bursty load on the efficiency cores whatever its QoS. Measured during
//! a 75 Hz Direct3D window: ~75% of the VMM's time ran there at ~2 GHz, so the guest's
//! per-frame work took about three times as long as on a performance core. A work interval
//! with a frame deadline is how an app's render loop tells the performance controller about
//! its frames. Intervals run only while the GPU queue thread sees at least [`ACTIVE_PASSES`]
//! passes per [`WINDOW`] (a 75 Hz window makes ~135); a static desktop, whose caret or clock
//! redraws now and then, keeps the default scheduling and its energy.
//! `BRIDGEVM_FRAME_WORKGROUP=0` turns this off.

use std::ffi::{c_char, c_int, c_void};
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
use std::sync::OnceLock;
use std::thread;
use std::time::{Duration, Instant};

/// How often the pacer checks the queue's pass rate.
const WINDOW: Duration = Duration::from_millis(250);
/// Queue passes per [`WINDOW`] that count as a frame stream (100 per second).
const ACTIVE_PASSES: u64 = 25;
/// Each interval's deadline, in display periods. On the A/B rig a deadline of one period
/// moved the group to the performance cores in every run, two periods only partly, and
/// four not at all.
const DEADLINE_PERIODS: u64 = 1;

#[repr(C)]
struct JoinToken {
    sig: u32,
    opaque: [u8; 36],
}

#[link(name = "AudioToolbox", kind = "framework")]
extern "C" {
    fn AudioWorkIntervalCreate(name: *const c_char, clock: u32, attr: *const c_void)
        -> *mut c_void;
}

extern "C" {
    fn os_workgroup_join(wg: *mut c_void, token: *mut JoinToken) -> c_int;
    fn os_workgroup_leave(wg: *mut c_void, token: *mut JoinToken);
    fn os_workgroup_interval_start(
        wg: *mut c_void,
        start: u64,
        deadline: u64,
        data: *mut c_void,
    ) -> c_int;
    fn os_workgroup_interval_finish(wg: *mut c_void, data: *mut c_void) -> c_int;
}

const OS_CLOCK_MACH_ABSOLUTE_TIME: u32 = 32;

pub(crate) struct FrameWorkgroup {
    /// The os_workgroup_interval_t, retained for the process.
    group: usize,
    passes: AtomicU64,
    intervals: AtomicU64,
}

static GROUP: OnceLock<Option<&'static FrameWorkgroup>> = OnceLock::new();

/// Start the group for this VM's 3D device; later [`join`] calls add their thread.
pub(crate) fn start(refresh_hz: u32) {
    if std::env::var("BRIDGEVM_FRAME_WORKGROUP").as_deref() == Ok("0") {
        return;
    }
    let group = GROUP.get_or_init(|| FrameWorkgroup::spawn(refresh_hz, WINDOW, ACTIVE_PASSES));
    if group.is_some() {
        println!("3D frames: vCPU work interval at {refresh_hz} Hz while frames stream (BRIDGEVM_FRAME_WORKGROUP=0 turns it off)");
    }
}

/// macOS traps if a worker exits while still joined. The raw pointer keeps
/// the guard on the joining thread; the group itself lives for the process.
#[must_use]
pub(crate) struct Membership {
    group: *mut c_void,
    token: Box<JoinToken>,
}

impl Drop for Membership {
    fn drop(&mut self) {
        // SAFETY: only a successful join constructs this thread-bound guard.
        unsafe { os_workgroup_leave(self.group, &mut *self.token) };
    }
}

pub(crate) fn join() -> Option<Membership> {
    GROUP.get().copied().flatten()?.join_current()
}

/// The GPU queue thread ran a pass.
pub(crate) fn note_queue_pass() {
    if let Some(Some(group)) = GROUP.get() {
        group.passes.fetch_add(1, Relaxed);
    }
}

impl FrameWorkgroup {
    fn spawn(refresh_hz: u32, window: Duration, active_passes: u64) -> Option<&'static Self> {
        // SAFETY: a static NUL-terminated name and no attributes.
        let group = unsafe {
            AudioWorkIntervalCreate(
                c"bridgevm-frames".as_ptr(),
                OS_CLOCK_MACH_ABSOLUTE_TIME,
                std::ptr::null(),
            )
        };
        if group.is_null() {
            eprintln!("3D frames: no work interval (AudioWorkIntervalCreate failed); vCPUs keep the default scheduling");
            return None;
        }
        let this: &'static Self = Box::leak(Box::new(Self {
            group: group as usize,
            passes: AtomicU64::new(0),
            intervals: AtomicU64::new(0),
        }));
        let period = Duration::from_nanos(1_000_000_000 / u64::from(refresh_hz.max(1)));
        thread::Builder::new()
            .name("bridgevm-frame-pacer".into())
            .spawn(move || this.pace(period, window, active_passes))
            .ok()?;
        Some(this)
    }

    fn join_current(&self) -> Option<Membership> {
        let group = self.group as *mut c_void;
        let mut token = Box::new(JoinToken {
            sig: 0,
            opaque: [0; 36],
        });
        // SAFETY: a live workgroup and a stable token retained until leave.
        let status = unsafe { os_workgroup_join(group, &mut *token) };
        if status != 0 {
            eprintln!("3D frames: a thread could not join the work interval ({status})");
            return None;
        }
        Some(Membership { group, token })
    }

    /// The pacer: waits out windows below the rate, then runs one interval per display
    /// period until a window falls below it again.
    fn pace(&self, period: Duration, window: Duration, active_passes: u64) {
        let Some(_membership) = self.join_current() else {
            return;
        };
        let ticks = MachTicks::new();
        let deadline = ticks.of(period) * DEADLINE_PERIODS;
        let group = self.group as *mut c_void;
        loop {
            let before = self.passes.load(Relaxed);
            thread::sleep(window);
            if self.passes.load(Relaxed) - before < active_passes {
                continue;
            }
            let (mut window_start, mut base) = (Instant::now(), self.passes.load(Relaxed));
            loop {
                let start = ticks.now();
                // SAFETY: a live workgroup this thread joined; intervals start and finish in turn.
                unsafe {
                    os_workgroup_interval_start(
                        group,
                        start,
                        start + deadline,
                        std::ptr::null_mut(),
                    )
                };
                self.intervals.fetch_add(1, Relaxed);
                thread::sleep(period);
                // SAFETY: as above.
                unsafe { os_workgroup_interval_finish(group, std::ptr::null_mut()) };
                if window_start.elapsed() >= window {
                    let passes = self.passes.load(Relaxed);
                    if passes - base < active_passes {
                        break;
                    }
                    (window_start, base) = (Instant::now(), passes);
                }
            }
        }
    }
}

pub(crate) struct MachTicks {
    numer: u64,
    denom: u64,
}

#[repr(C)]
struct Timebase {
    numer: u32,
    denom: u32,
}

extern "C" {
    fn mach_timebase_info(info: *mut Timebase) -> c_int;
}

impl MachTicks {
    pub(crate) fn new() -> Self {
        let mut info = Timebase { numer: 1, denom: 1 };
        // SAFETY: fills a local struct.
        unsafe { mach_timebase_info(&mut info) };
        Self {
            numer: u64::from(info.numer.max(1)),
            denom: u64::from(info.denom.max(1)),
        }
    }

    pub(crate) fn of(&self, duration: Duration) -> u64 {
        duration.as_nanos() as u64 * self.denom / self.numer
    }

    fn now(&self) -> u64 {
        crate::host_time_ticks()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A loaded CI runner can oversleep a short sleep many times over, for this thread and
    /// the pacer alike. So a stream adds a whole window's worth of passes each step, and the
    /// checks that need the pacer to act wait up to [`PATIENCE`] for it.
    const PATIENCE: Duration = Duration::from_secs(10);

    /// A trickle: one pass every 20 ms for 300 ms (2-3 per 50 ms window, fewer if slow).
    fn trickle(group: &FrameWorkgroup) {
        let end = Instant::now() + Duration::from_millis(300);
        while Instant::now() < end {
            group.passes.fetch_add(1, Relaxed);
            thread::sleep(Duration::from_millis(20));
        }
    }

    /// Stream passes until `done` holds or [`PATIENCE`] runs out; returns whether it held.
    fn stream_until(group: &FrameWorkgroup, done: impl Fn() -> bool) -> bool {
        let end = Instant::now() + PATIENCE;
        while Instant::now() < end {
            if done() {
                return true;
            }
            group.passes.fetch_add(10, Relaxed);
            thread::sleep(Duration::from_millis(2));
        }
        done()
    }

    #[test]
    fn joined_worker_can_exit_and_be_replaced_on_reboot() {
        let group = FrameWorkgroup::spawn(60, WINDOW, ACTIVE_PASSES).unwrap();
        for _ in 0..2 {
            thread::spawn(move || {
                let _membership = group.join_current().expect("join the frame interval");
            })
            .join()
            .unwrap();
        }
    }

    #[test]
    fn intervals_run_only_while_queue_passes_stream() {
        // 200 Hz periods; a stream is at least 10 passes per 50 ms window.
        let group =
            FrameWorkgroup::spawn(200, Duration::from_millis(50), 10).expect("a work interval");
        thread::sleep(Duration::from_millis(120));
        assert_eq!(group.intervals.load(Relaxed), 0, "no passes: no intervals");
        trickle(group);
        assert_eq!(
            group.intervals.load(Relaxed),
            0,
            "a trickle (2-3 per window): no intervals"
        );
        let intervals = || group.intervals.load(Relaxed);
        assert!(
            stream_until(group, || intervals() >= 5),
            "a stream: intervals ({})",
            intervals()
        );
        let streaming = intervals();
        assert!(
            stream_until(group, || intervals() >= streaming + 5),
            "a stream: intervals keep running ({streaming} -> {})",
            intervals()
        );
        // The stream ended: within PATIENCE the count holds still for 400 ms.
        let end = Instant::now() + PATIENCE;
        let stopped = loop {
            let before = intervals();
            thread::sleep(Duration::from_millis(400));
            if intervals() == before || Instant::now() >= end {
                break before;
            }
        };
        assert_eq!(intervals(), stopped, "the stream ended: no more intervals");
    }
}
