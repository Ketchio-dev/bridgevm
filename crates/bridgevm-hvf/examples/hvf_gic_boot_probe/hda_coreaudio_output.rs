//! The output AudioQueue and the thread that pauses, starts and replaces it
//! (hda_coreaudio_watch.rs says when).
//!
//! The producer, the callback and the default-output listener only raise flags:
//! every AudioQueue call runs on the supervisor, never under the platform lock.

use std::ffi::c_void;
use std::ptr;
use std::sync::atomic::Ordering::Relaxed;
use std::sync::Arc;
use std::thread::{self, JoinHandle};
use std::time::Instant;

use super::hda_audio_queue::{
    AudioQueue, AudioQueueBuffer, AudioQueueEnqueueBuffer, AudioStreamBasicDescription,
    DefaultDeviceListener, QueueContext, DEFAULT_OUTPUT,
};
use super::hda_coreaudio_playback::fill;
use super::hda_coreaudio_stats::Shared;
use super::hda_coreaudio_watch::{QueueWatch, Step};

type OutputQueue = AudioQueue<Arc<Shared>>;

/// 30 ms, all of it output delay.
const BUFFERS: usize = 3;

/// A queue on the current default output with silent buffers, not started.
fn open(shared: &Arc<Shared>) -> Result<OutputQueue, String> {
    unsafe {
        AudioQueue::new(
            Arc::clone(shared),
            |format, context, queue| {
                AudioQueueNewOutput(
                    format,
                    output_callback,
                    context,
                    ptr::null_mut(),
                    ptr::null(),
                    0,
                    queue,
                )
            },
            BUFFERS,
            |buffer| buffer.output().fill(0),
        )
    }
}

unsafe extern "C" fn output_callback(
    user_data: *mut c_void,
    queue: *mut c_void,
    buffer: *mut AudioQueueBuffer,
) {
    let context = &*(user_data as *const QueueContext<Arc<Shared>>);
    if context.closing() {
        return; // the ring may already be the next queue's
    }
    let shared = &context.shared;
    fill((*buffer).output(), shared);
    let status = AudioQueueEnqueueBuffer(queue, buffer, 0, ptr::null());
    // A queue that closed meanwhile refused the buffer because it is stopping.
    if status != 0 && !context.closing() {
        shared.enqueue_errors.fetch_add(1, Relaxed);
        shared.output.note_enqueue_failed(status);
    }
}

/// The supervisor thread, which owns the queue, and the default-output listener.
pub(super) struct Output {
    shared: Arc<Shared>,
    supervisor: Option<JoinHandle<OutputQueue>>,
    listener: Option<DefaultDeviceListener>,
}

impl Output {
    pub(super) fn start(shared: &Arc<Shared>) -> Result<Self, String> {
        let queue = open(shared)?;
        queue.start()?;
        let supervised = Arc::clone(shared);
        let supervisor = thread::Builder::new()
            .name("hda-coreaudio".into())
            .spawn(move || supervise(queue, &supervised))
            .map_err(|error| format!("supervisor thread: {error}"))?;
        let weak = Arc::downgrade(shared);
        let changed = Box::new(move || {
            if let Some(shared) = weak.upgrade() {
                shared.output.note_default_output_changed();
            }
        });
        let listener = DefaultDeviceListener::add(DEFAULT_OUTPUT, changed)
            .map_err(|error| {
                eprintln!("hda CoreAudio output: will not follow default output changes, {error}")
            })
            .ok();
        Ok(Self {
            shared: Arc::clone(shared),
            supervisor: Some(supervisor),
            listener,
        })
    }

    /// End the supervisor and close its queue: the stop and dispose statuses.
    pub(super) fn close(&mut self) -> [i32; 2] {
        self.listener = None;
        self.shared.output.request_stop();
        // A supervisor that panicked said so and closed its queue as it unwound.
        match self.supervisor.take().map(JoinHandle::join) {
            Some(Ok(mut queue)) => queue.close(),
            _ => [-1, -1],
        }
    }
}

// The app reads these two: the second shows a notice until the first
// (HvfAudioNotice.outputNotOpenPrefix / outputMovedPrefix).
const OUTPUT_MOVED: &str =
    "HDA CoreAudio output: sound now plays on the Mac's current default output";
const OUTPUT_NOT_OPEN: &str = "HDA CoreAudio output: the Mac's current default output did not open";

fn supervise(mut queue: OutputQueue, shared: &Arc<Shared>) -> OutputQueue {
    let control = &shared.output;
    control.register_supervisor(thread::current());
    let mut watch = QueueWatch::new(control.writes(), Instant::now());
    // Why the queue needs replacing; a replacement that failed is tried again at
    // every later wake.
    let mut broken: Option<&str> = None;
    let mut reported = false;
    while !control.stopping() {
        let now = Instant::now();
        let step = watch.step(control.writes(), now);
        match step {
            Some(Step::Pause) => {
                // Published before the write count is read again, so a write
                // racing this pause is either read next or wakes us.
                control.set_paused(true);
                queue.pause();
                // A resumed queue sometimes asked for 30 ms of samples every
                // 11 ms, draining the reserve in the middle of a short sound.
                // Prepare a fresh queue during idle. If opening it fails,
                // the paused one is still available for the next write.
                let _ = replace(&mut queue, shared, false);
            }
            Some(Step::Start) => {
                control.set_paused(false);
                if queue.start().is_err() {
                    broken = Some("the paused output did not start");
                }
            }
            None => {}
        }
        if let Some(status) = control.take_enqueue_failed() {
            control.notice(format!(
                "hda CoreAudio callback enqueue: state=active reason=active-enqueue-failure osstatus={status} expected=false"
            ));
            broken = Some("a buffer could not be queued");
        }
        if control.take_default_output_changed() {
            broken = Some("the Mac's default output changed");
        }
        if broken.is_none()
            && watch.silent(now, shared.playback.last_callback(), || queue.is_running())
        {
            broken = Some("the output stopped running");
        }
        if let Some(reason) = broken {
            match replace(&mut queue, shared, watch.playing()) {
                Ok(()) => {
                    control.notice(format!("{OUTPUT_MOVED} ({reason})"));
                    (broken, reported) = (None, false);
                }
                Err(error) if !std::mem::replace(&mut reported, true) => {
                    control.notice(format!(
                        "{OUTPUT_NOT_OPEN} after {reason} ({error}); trying again while the guest plays"
                    ));
                }
                Err(_) => {}
            }
            watch.note_replaced(Instant::now());
        }
        if step == Some(Step::Pause) {
            continue;
        }
        match watch.sleep(now) {
            Some(timeout) => thread::park_timeout(timeout),
            None => thread::park(),
        }
    }
    queue
}

/// Put a new queue on the current default output in the old one's place. The ring
/// and every counter carry over.
fn replace(queue: &mut OutputQueue, shared: &Arc<Shared>, play: bool) -> Result<(), String> {
    let fresh = open(shared)?;
    // Before the new queue starts: two queues must never drain the ring at once.
    queue.close();
    *queue = fresh;
    if play {
        queue.start()?;
    }
    Ok(())
}

type OutputCallback = unsafe extern "C" fn(*mut c_void, *mut c_void, *mut AudioQueueBuffer);

extern "C" {
    fn AudioQueueNewOutput(
        format: *const AudioStreamBasicDescription,
        callback: OutputCallback,
        user_data: *mut c_void,
        callback_run_loop: *mut c_void,
        callback_run_loop_mode: *const c_void,
        flags: u32,
        queue: *mut *mut c_void,
    ) -> i32;
}
