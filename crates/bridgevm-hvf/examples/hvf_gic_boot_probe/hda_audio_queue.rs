//! What playback and the microphone share: an AudioQueue on the Mac's current
//! default device, and the listener that says when that device changes.
//!
//! A queue names no device, so it stays on the one that was the default when it
//! was created; both users open a new queue to move.

use std::ffi::c_void;
use std::ptr;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::Ordering::{Acquire, Release};

pub(super) const SAMPLE_RATE: u32 = 48_000;
pub(super) const CHANNELS: u8 = 2;
pub(super) const BITS_PER_CHANNEL: u8 = 16;
pub(super) const FRAME_BYTES: usize = 4;
/// 10 ms.
pub(super) const BUFFER_BYTES: usize = 480 * FRAME_BYTES;

const QUEUE_PROPERTY_IS_RUNNING: u32 = u32::from_be_bytes(*b"aqrn");

#[repr(C)]
pub(super) struct AudioStreamBasicDescription {
    sample_rate: f64,
    format_id: u32,
    format_flags: u32,
    bytes_per_packet: u32,
    frames_per_packet: u32,
    bytes_per_frame: u32,
    channels_per_frame: u32,
    bits_per_channel: u32,
    reserved: u32,
}

/// s16le 48 kHz stereo.
const FORMAT: AudioStreamBasicDescription = AudioStreamBasicDescription {
    sample_rate: SAMPLE_RATE as f64,
    format_id: u32::from_be_bytes(*b"lpcm"),
    format_flags: 1 << 2 | 1 << 3, // signed integer, packed
    bytes_per_packet: FRAME_BYTES as u32,
    frames_per_packet: 1,
    bytes_per_frame: FRAME_BYTES as u32,
    channels_per_frame: CHANNELS as u32,
    bits_per_channel: BITS_PER_CHANNEL as u32,
    reserved: 0,
};

#[repr(C)]
pub(super) struct AudioQueueBuffer {
    capacity: u32,
    data: *mut c_void,
    size: u32,
    user_data: *mut c_void,
    packet_description_capacity: u32,
    packet_descriptions: *mut c_void,
    packet_description_count: u32,
}

impl AudioQueueBuffer {
    /// The whole buffer, marked full: what an output callback fills.
    pub(super) unsafe fn output(&mut self) -> &mut [u8] {
        self.size = self.capacity;
        std::slice::from_raw_parts_mut(self.data.cast(), self.capacity as usize)
    }

    /// What an input callback was given.
    pub(super) unsafe fn input(&self) -> &[u8] {
        if self.size == 0 {
            return &[];
        }
        std::slice::from_raw_parts(self.data.cast(), self.size as usize)
    }
}

/// What a queue's callback receives as its user data.
pub(super) struct QueueContext<T> {
    pub(super) shared: T,
    closing: AtomicBool,
}

impl<T> QueueContext<T> {
    /// The queue is stopping: its callbacks touch nothing and keep their buffers.
    pub(super) fn closing(&self) -> bool {
        self.closing.load(Acquire)
    }
}

/// One AudioQueue and its callback context. Dropping it closes it.
pub(super) struct AudioQueue<T> {
    queue: *mut c_void,
    context: *mut QueueContext<T>,
}

// One thread at a time owns the queue; its callbacks only share the context.
unsafe impl<T: Send + Sync> Send for AudioQueue<T> {}

impl<T> AudioQueue<T> {
    /// A stopped queue with `buffers` of BUFFER_BYTES enqueued. `create` calls AudioQueueNewOutput
    /// or AudioQueueNewInput with this format, user data and place for the queue.
    pub(super) unsafe fn new(
        shared: T,
        create: impl FnOnce(*const AudioStreamBasicDescription, *mut c_void, *mut *mut c_void) -> i32,
        buffers: usize,
        prepare: impl Fn(&mut AudioQueueBuffer),
    ) -> Result<Self, String> {
        let context = Box::into_raw(Box::new(QueueContext {
            shared,
            closing: AtomicBool::new(false),
        }));
        let mut queue = ptr::null_mut();
        let status = create(&FORMAT, context.cast(), &mut queue);
        if status != 0 {
            drop(Box::from_raw(context));
            return Err(status_error("creating the AudioQueue", status));
        }
        // From here a failure drops `this`, which disposes the queue.
        let this = Self { queue, context };
        for _ in 0..buffers {
            let mut buffer = ptr::null_mut();
            let status = AudioQueueAllocateBuffer(queue, BUFFER_BYTES as u32, &mut buffer);
            if status != 0 {
                return Err(status_error("AudioQueueAllocateBuffer", status));
            }
            prepare(&mut *buffer);
            let status = AudioQueueEnqueueBuffer(queue, buffer, 0, ptr::null());
            if status != 0 {
                return Err(status_error("AudioQueueEnqueueBuffer", status));
            }
        }
        Ok(this)
    }

    /// Start, or resume after `pause`.
    pub(super) fn start(&self) -> Result<(), String> {
        match unsafe { AudioQueueStart(self.queue, ptr::null()) } {
            0 => Ok(()),
            status => Err(status_error("AudioQueueStart", status)),
        }
    }

    /// Keeps the enqueued buffers. A failure only leaves the device running.
    pub(super) fn pause(&self) {
        unsafe { AudioQueuePause(self.queue) };
    }

    /// A queue whose state cannot be read is not running.
    pub(super) fn is_running(&self) -> bool {
        let (mut running, mut size) = (0u32, 4u32);
        let status = unsafe {
            AudioQueueGetProperty(
                self.queue,
                QUEUE_PROPERTY_IS_RUNNING,
                (&mut running as *mut u32).cast(),
                &mut size,
            )
        };
        status == 0 && running != 0
    }

    /// Stop at once and dispose; the two statuses. Both are synchronous, so none
    /// of its callbacks runs afterwards.
    pub(super) fn close(&mut self) -> [i32; 2] {
        if self.queue.is_null() {
            return [0, 0];
        }
        let queue = std::mem::replace(&mut self.queue, ptr::null_mut());
        unsafe {
            (*self.context).closing.store(true, Release);
            let stop = AudioQueueStop(queue, 1);
            let dispose = AudioQueueDispose(queue, 1);
            if dispose == 0 {
                drop(Box::from_raw(self.context));
            }
            [stop, dispose]
        }
    }
}

impl<T> Drop for AudioQueue<T> {
    fn drop(&mut self) {
        self.close();
    }
}

pub(super) fn status_error(operation: &str, status: i32) -> String {
    format!("{operation} failed with OSStatus {status} ({status:#010x})")
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(super) struct PropertyAddress {
    selector: u32,
    scope: u32,
    element: u32,
}

const SYSTEM_OBJECT: u32 = 1;
/// kAudioHardwarePropertyDefaultOutputDevice.
pub(super) const DEFAULT_OUTPUT: PropertyAddress = PropertyAddress {
    selector: u32::from_be_bytes(*b"dOut"),
    scope: u32::from_be_bytes(*b"glob"),
    element: 0,
};
/// kAudioHardwarePropertyDefaultInputDevice.
pub(super) const DEFAULT_INPUT: PropertyAddress = PropertyAddress {
    selector: u32::from_be_bytes(*b"dIn "),
    ..DEFAULT_OUTPUT
};

type PropertyListener = unsafe extern "C" fn(u32, u32, *const PropertyAddress, *mut c_void) -> i32;

/// What a default-device listener calls. It holds only weak references.
pub(super) type DeviceChanged = Box<dyn Fn() + Send + Sync>;

/// A listener for a default-device property. The HAL calls it on its own
/// notification thread; the probe runs no run loop and needs none (checked on
/// macOS 27.0.1).
pub(super) struct DefaultDeviceListener {
    address: PropertyAddress,
    /// A leaked `DeviceChanged`: a notification already under way when the
    /// listener is removed may still call it, so it is never freed.
    data: *mut c_void,
}

// Only the pointer moves between threads; what it points to is never freed.
unsafe impl Send for DefaultDeviceListener {}

impl DefaultDeviceListener {
    pub(super) fn add(address: PropertyAddress, changed: DeviceChanged) -> Result<Self, String> {
        let data = Box::into_raw(Box::new(changed)).cast::<c_void>();
        let status = unsafe {
            AudioObjectAddPropertyListener(SYSTEM_OBJECT, &address, default_device_changed, data)
        };
        if status != 0 {
            unsafe { drop(Box::from_raw(data.cast::<DeviceChanged>())) };
            return Err(status_error("AudioObjectAddPropertyListener", status));
        }
        Ok(Self { address, data })
    }
}

impl Drop for DefaultDeviceListener {
    fn drop(&mut self) {
        unsafe {
            AudioObjectRemovePropertyListener(
                SYSTEM_OBJECT,
                &self.address,
                default_device_changed,
                self.data,
            )
        };
    }
}

unsafe extern "C" fn default_device_changed(
    _object: u32,
    _count: u32,
    _addresses: *const PropertyAddress,
    data: *mut c_void,
) -> i32 {
    unsafe { (*data.cast::<DeviceChanged>())() };
    0
}

extern "C" {
    fn AudioQueueAllocateBuffer(
        queue: *mut c_void,
        buffer_byte_size: u32,
        buffer: *mut *mut AudioQueueBuffer,
    ) -> i32;
    pub(super) fn AudioQueueEnqueueBuffer(
        queue: *mut c_void,
        buffer: *mut AudioQueueBuffer,
        packet_description_count: u32,
        packet_descriptions: *const c_void,
    ) -> i32;
    fn AudioQueueStart(queue: *mut c_void, start_time: *const c_void) -> i32;
    fn AudioQueuePause(queue: *mut c_void) -> i32;
    fn AudioQueueStop(queue: *mut c_void, immediate: u8) -> i32;
    fn AudioQueueDispose(queue: *mut c_void, immediate: u8) -> i32;
    fn AudioQueueGetProperty(
        queue: *mut c_void,
        property: u32,
        data: *mut c_void,
        size: *mut u32,
    ) -> i32;
}

#[link(name = "CoreAudio", kind = "framework")]
extern "C" {
    fn AudioObjectAddPropertyListener(
        object: u32,
        address: *const PropertyAddress,
        listener: PropertyListener,
        data: *mut c_void,
    ) -> i32;
    fn AudioObjectRemovePropertyListener(
        object: u32,
        address: *const PropertyAddress,
        listener: PropertyListener,
        data: *mut c_void,
    ) -> i32;
}
