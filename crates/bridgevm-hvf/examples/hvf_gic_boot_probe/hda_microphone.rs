//! The Mac's default input as the guest microphone (BRIDGEVM_HDA_MICROPHONE=1).
//!
//! The controller calls this source under the platform lock, so there it only
//! moves bytes and flips flags. A supervisor thread owns the AudioQueue: it
//! opens an input queue on the Mac's current default input when the guest's
//! capture stream starts and closes it STOP_GRACE after the stream stops. A
//! guest that restarts capture within the grace keeps its queue, and the Mac's
//! microphone indicator turns off soon after a call ends. No AudioQueue call
//! runs under the platform lock.
//!
//! Captured PCM crosses an AtomicPcmRing of RING_BYTES. The guest reads only
//! once PRIME_BYTES are buffered, so 10 ms input callbacks and 5 ms guest polls
//! do not alternate audio with silence. An empty ring reads silence and primes
//! again. A ring above HIGH_WATER_BYTES drops its oldest audio down to the
//! prime level, which bounds the delay when the Mac's input clock runs ahead;
//! a full ring drops new input. A new capture stream starts from an empty ring,
//! and so does the guest's first read after a pause closed the queue.
//! A queue that cannot open queues one line, printed by the next guest read so
//! it comes before the final report. The guest records silence, and the queue is
//! tried again every STALL while it does.
//!
//! When the Mac's default input changes (AirPods connect, say), the supervisor
//! closes the queue, its callbacks ended, and while the guest captures opens a
//! new one on the new default. The ring keeps its audio and the guest's stream
//! carries on. A burst of changes makes one reopen.
//!
//! A queue that delivered input and then delivers nothing for STALL (its
//! callbacks stopped, as after a coreaudiod restart) is reopened the same way.
//! A queue that never delivered is left alone, so an input that opens but
//! stays silent does not reopen in a loop.

use super::hda_audio_queue::{
    AudioQueue, AudioQueueBuffer, AudioQueueEnqueueBuffer, AudioStreamBasicDescription,
    DefaultDeviceListener, DeviceChanged, QueueContext, BITS_PER_CHANNEL, CHANNELS, DEFAULT_INPUT,
    FRAME_BYTES, SAMPLE_RATE,
};
use super::hda_coreaudio_atomic_ring::AtomicPcmRing;
use bridgevm_hvf::hda::HdaPcmSource;
use std::ffi::c_void;
use std::ptr;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

const BYTES_PER_MS: usize = 48 * FRAME_BYTES;
const RING_BYTES: usize = 200 * BYTES_PER_MS;
const PRIME_BYTES: usize = 30 * BYTES_PER_MS;
const HIGH_WATER_BYTES: usize = 120 * BYTES_PER_MS;
pub(crate) const STOP_GRACE: Duration = Duration::from_secs(1);
/// An input queue delivers a buffer every 10 ms; this long without one means it stopped.
/// Also the time between tries to open one.
const STALL: Duration = Duration::from_secs(2);
/// 100 ms: CoreAudio drops input while no buffer is free, so a callback thread
/// that a busy Mac holds up must not run out. They add no delay.
const BUFFERS: usize = 10;

/// A started input queue; dropping it stops and disposes the queue.
pub(crate) type RunningInput = Box<dyn Send>;
/// Opens and starts an input queue that publishes into the ring.
pub(crate) type OpenInput = Box<dyn FnMut(Arc<CaptureRing>) -> Result<RunningInput, String> + Send>;

pub(crate) struct CaptureRing {
    ring: AtomicPcmRing,
    /// Input callbacks so far; the supervisor's stall check reads it.
    published: AtomicU64,
}

impl CaptureRing {
    /// The input callback's publish: whole frames, dropped when the ring is full.
    pub(crate) fn publish(&self, pcm: &[u8]) {
        self.published.fetch_add(1, Ordering::Relaxed);
        let whole = pcm.len() / FRAME_BYTES * FRAME_BYTES;
        let _ = self.ring.publish(&pcm[..whole], &[]);
    }
}

/// The production `OpenInput`: a started queue on the current default input.
pub(crate) fn open_default_input(ring: Arc<CaptureRing>) -> Result<RunningInput, String> {
    let queue = unsafe {
        AudioQueue::new(
            ring,
            |format, context, queue| {
                AudioQueueNewInput(
                    format,
                    input_callback,
                    context,
                    ptr::null_mut(),
                    ptr::null(),
                    0,
                    queue,
                )
            },
            BUFFERS,
            |_| {},
        )
    }?;
    queue.start()?;
    Ok(Box::new(queue))
}

unsafe extern "C" fn input_callback(
    user_data: *mut c_void,
    queue: *mut c_void,
    buffer: *mut AudioQueueBuffer,
    _start_time: *const c_void,
    _packet_count: u32,
    _packet_descriptions: *const c_void,
) {
    let context = &*(user_data as *const QueueContext<Arc<CaptureRing>>);
    if context.closing() {
        return;
    }
    context.shared.publish((*buffer).input());
    AudioQueueEnqueueBuffer(queue, buffer, 0, ptr::null());
}

type InputCallback = unsafe extern "C" fn(
    *mut c_void,
    *mut c_void,
    *mut AudioQueueBuffer,
    *const c_void,
    u32,
    *const c_void,
);

extern "C" {
    fn AudioQueueNewInput(
        format: *const AudioStreamBasicDescription,
        callback: InputCallback,
        user_data: *mut c_void,
        callback_run_loop: *mut c_void,
        callback_run_loop_mode: *const c_void,
        flags: u32,
        queue: *mut *mut c_void,
    ) -> i32;
}

#[derive(Default)]
struct Control {
    capturing: AtomicBool,
    /// The Mac's default input changed since the supervisor last looked.
    input_changed: AtomicBool,
    /// The queue closed while the VM was paused: the ring holds audio from the pause.
    paused_audio: AtomicBool,
    shutdown: AtomicBool,
}

pub(crate) struct MicrophoneSource {
    ring: Arc<CaptureRing>,
    control: Arc<Control>,
    notices: Arc<Mutex<Vec<String>>>,
    supervisor: Option<JoinHandle<()>>,
    listener: Option<DefaultDeviceListener>,
    primed: bool,
}

impl MicrophoneSource {
    pub(crate) fn new(open: OpenInput, grace: Duration) -> Result<Self, String> {
        Self::with(open, grace, STALL, || crate::pause_gate::GATE.paused())
    }

    /// `paused` is the VM's pause (pause_gate.rs): a paused VM does not hold the Mac microphone.
    fn with(
        open: OpenInput,
        grace: Duration,
        stall: Duration,
        paused: impl Fn() -> bool + Send + 'static,
    ) -> Result<Self, String> {
        let ring = Arc::new(CaptureRing {
            ring: AtomicPcmRing::new(RING_BYTES),
            published: AtomicU64::new(0),
        });
        let control = Arc::new(Control::default());
        let notices = Arc::new(Mutex::new(Vec::new()));
        let supervisor = {
            let (ring, control, notices) = (ring.clone(), control.clone(), notices.clone());
            thread::Builder::new()
                .name("hda-microphone".into())
                .spawn(move || supervise(&control, &ring, open, grace, stall, &notices, paused))
                .map_err(|error| format!("supervisor thread: {error}"))?
        };
        Ok(Self {
            ring,
            control,
            notices,
            supervisor: Some(supervisor),
            listener: None,
            primed: false,
        })
    }

    /// Follow the Mac's default input while this source lives. Only the
    /// production open path (hda_capture_setup.rs) listens; tests call
    /// `input_changed` themselves.
    pub(crate) fn follow_default_input(&mut self) -> Result<(), String> {
        self.listener = Some(DefaultDeviceListener::add(
            DEFAULT_INPUT,
            self.input_changed(),
        )?);
        Ok(())
    }

    /// What the listener calls on the HAL's thread: the supervisor moves an active
    /// capture to the new default input. Once the source is gone it does nothing.
    fn input_changed(&self) -> DeviceChanged {
        let control = Arc::downgrade(&self.control);
        let supervisor = self.supervisor.as_ref().map(|it| it.thread().clone());
        Box::new(move || {
            if let (Some(control), Some(supervisor)) = (control.upgrade(), &supervisor) {
                control.input_changed.store(true, Ordering::Release);
                supervisor.unpark();
            }
        })
    }

    fn wake_supervisor(&self) {
        if let Some(supervisor) = &self.supervisor {
            supervisor.thread().unpark();
        }
    }
}

impl HdaPcmSource for MicrophoneSource {
    fn read_pcm(&mut self, out: &mut [u8], rate: u32, channels: u8, bits: u8) -> usize {
        if let Ok(mut notices) = self.notices.try_lock() {
            for line in notices.drain(..) {
                eprintln!("{line}");
            }
        }
        if (rate, channels, bits) != (SAMPLE_RATE, CHANNELS, BITS_PER_CHANNEL) {
            return 0;
        }
        let Some(mut consumer) = self.ring.ring.try_consumer() else {
            return 0;
        };
        if self.control.paused_audio.swap(false, Ordering::AcqRel) {
            let stale = consumer.len();
            consumer.discard(stale);
            self.primed = false;
        }
        let buffered = consumer.len();
        if buffered > HIGH_WATER_BYTES {
            consumer.discard(buffered - PRIME_BYTES);
        }
        if !self.primed {
            if consumer.len() < PRIME_BYTES {
                return 0;
            }
            self.primed = true;
        }
        let filled = consumer.drain_into(out);
        if filled + FRAME_BYTES <= out.len() {
            self.primed = false; // ran dry: prime again
        }
        filled
    }

    fn stream_started(&mut self) {
        self.control.paused_audio.store(false, Ordering::Release);
        if let Some(mut consumer) = self.ring.ring.try_consumer() {
            let stale = consumer.len();
            consumer.discard(stale);
        }
        self.primed = false;
        self.control.capturing.store(true, Ordering::Release);
        self.wake_supervisor();
    }

    fn stream_stopped(&mut self) {
        self.control.capturing.store(false, Ordering::Release);
        self.wake_supervisor();
    }
}

impl Drop for MicrophoneSource {
    /// Closes an open queue on the supervisor thread before returning. Prints
    /// nothing: the final report may already have ended.
    fn drop(&mut self) {
        self.listener = None;
        self.control.shutdown.store(true, Ordering::Release);
        if let Some(supervisor) = self.supervisor.take() {
            supervisor.thread().unpark();
            let _ = supervisor.join();
        }
    }
}

const PAUSE_POLL: Duration = Duration::from_millis(250);

/// Whether an open queue's callbacks stopped after it had delivered input.
struct StallWatch {
    seen: u64,
    since: Instant,
    delivered: bool,
}

impl StallWatch {
    fn new(ring: &CaptureRing) -> Self {
        Self {
            seen: ring.published.load(Ordering::Relaxed),
            since: Instant::now(),
            delivered: false,
        }
    }

    fn stalled(&mut self, ring: &CaptureRing, stall: Duration) -> bool {
        let published = ring.published.load(Ordering::Relaxed);
        if published != self.seen {
            *self = Self {
                seen: published,
                since: Instant::now(),
                delivered: true,
            };
            return false;
        }
        self.delivered && self.since.elapsed() >= stall
    }
}

fn supervise(
    control: &Control,
    ring: &Arc<CaptureRing>,
    mut open: OpenInput,
    grace: Duration,
    stall: Duration,
    notices: &Mutex<Vec<String>>,
    paused: impl Fn() -> bool,
) {
    let mut input: Option<RunningInput> = None;
    let mut watch = StallWatch::new(ring);
    let mut failed_at: Option<Instant> = None; // the last try to open, if it failed
    let mut reported = false;
    let mut stall_reported = false;
    let mut idle_since: Option<Instant> = None;
    while !control.shutdown.load(Ordering::Acquire) {
        if control.input_changed.swap(false, Ordering::AcqRel) {
            // The ring takes one producer: the old queue stops and is disposed,
            // its callbacks ended, before a new one opens on the new default.
            // `reported` stays: a new input that opens says so, which clears the app's notice.
            input = None;
            idle_since = None;
            failed_at = None;
        }
        // A paused VM captures nothing, so it lets go of the Mac microphone like an idle guest
        // (the orange indicator goes off); the capture opens again on resume. Nothing wakes this
        // thread on pause or resume, so it looks again every PAUSE_POLL while the guest captures.
        let wanted = control.capturing.load(Ordering::Acquire);
        if wanted && !paused() {
            idle_since = None;
            if input.is_some() && watch.stalled(ring, stall) {
                // Dropping the stopped queue ends its callbacks before a new one opens.
                input = None;
                if !std::mem::replace(&mut stall_reported, true) {
                    notices.lock().unwrap().push(
                        "HDA capture: the Mac microphone stopped delivering audio; \
                         BridgeVM opened it again"
                            .into(),
                    );
                }
            }
            if input.is_none() && failed_at.is_none_or(|at| at.elapsed() >= stall) {
                failed_at = None;
                match open(Arc::clone(ring)) {
                    Ok(running) => {
                        input = Some(running);
                        watch = StallWatch::new(ring);
                        if std::mem::replace(&mut reported, false) {
                            // Clears the app's notice (HvfAudioNotice.microphoneOnPrefix).
                            notices
                                .lock()
                                .unwrap()
                                .push("HDA capture: the Mac microphone is on again".into());
                        }
                    }
                    Err(error) => {
                        failed_at = Some(Instant::now());
                        if !std::mem::replace(&mut reported, true) {
                            // The app shows a notice for this line's start (HvfAudioNotice.microphoneOffPrefix).
                            notices.lock().unwrap().push(format!(
                                "HDA capture: the Mac microphone did not start ({error}); \
                                 the guest microphone records silence until it does"
                            ));
                        }
                    }
                }
            }
            thread::park_timeout(PAUSE_POLL.min(stall));
            continue;
        }
        failed_at = None;
        if input.is_none() {
            if wanted {
                thread::park_timeout(PAUSE_POLL);
            } else {
                thread::park();
            }
            continue;
        }
        let since = *idle_since.get_or_insert_with(Instant::now);
        match grace.checked_sub(since.elapsed()) {
            Some(left) if !left.is_zero() => thread::park_timeout(left),
            _ => {
                input = None;
                idle_since = None;
                if wanted {
                    // Closed by the pause, its callbacks ended: Windows' next read drops what it
                    // recorded during the pause.
                    control.paused_audio.store(true, Ordering::Release);
                }
            }
        }
    }
}

#[cfg(test)]
#[path = "hda_microphone_tests.rs"]
mod tests;
