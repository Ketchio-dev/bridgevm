//! The 3D device's control-queue kicks, handed to a host thread.
//!
//! viogpu3d kicks the control queue while it holds its ctrl-queue spinlock at
//! DISPATCH_LEVEL, so every microsecond the kick's MMIO exit spent running
//! commands was guest kernel time. With a wake set
//! ([`VirtioPciGpu::set_queue_wake`]), a kick only marks the queue pending
//! here and unparks the registered thread, which runs it under the platform
//! lock ([`VirtioPciGpu::service_queue`]), as QEMU's notify only schedules its
//! control-queue bottom half. The cursor queue and the 2D device keep running
//! kicks inline. A device reset keeps the wake: a pass after it finds the
//! queues disabled and posts nothing.

use super::*;
use crate::fwcfg::GuestMemoryMut;
use std::sync::atomic::{AtomicBool, Ordering::SeqCst};
use std::sync::{Arc, OnceLock};
use std::thread::{self, Thread};

/// Kicks waiting for the queue thread, readable without the platform lock.
#[derive(Debug, Default)]
pub struct VirtioGpuQueueWake {
    pending: AtomicBool,
    waiter: OnceLock<Thread>,
}

impl VirtioGpuQueueWake {
    /// Make the current thread the one a wake unparks.
    pub fn register_current_thread(&self) {
        let _ = self.waiter.set(thread::current());
    }

    /// Ask for a pass. Wakes coalesce: only the first since the last
    /// [`Self::take`] unparks the thread.
    pub fn wake(&self) {
        if !self.pending.swap(true, SeqCst) {
            if let Some(waiter) = self.waiter.get() {
                waiter.unpark();
            }
        }
    }

    /// Claim the wakes so far, before a pass: one during it asks for another.
    pub fn take(&self) -> bool {
        self.pending.swap(false, SeqCst)
    }
}

impl VirtioPciGpu {
    /// Hand control-queue kicks to the thread `wake` unparks. Only the 3D
    /// device takes it; `false`, with nothing changed, on the 2D device.
    /// With unlocked copies on (`set_unlocked_copy`), a pass can leave a blob
    /// flush's copy for the thread to run unlocked (unlocked_copy.rs).
    pub fn set_queue_wake(&mut self, wake: Arc<VirtioGpuQueueWake>) -> bool {
        if !self.gpu.three_d.has_backend() {
            return false;
        }
        self.gpu.queue_wake = Some(wake);
        true
    }

    /// The queue thread's pass, under the platform lock: the control queue
    /// as a kick ran it inline, then the fences retired since. The caller
    /// drains the MSI-X and takes the copy the pass queued, which it
    /// finishes before the next pass.
    pub fn service_queue(&mut self, mem: &mut dyn GuestMemoryMut) {
        debug_assert!(!self.gpu.copy_pending());
        self.gpu.process_control_queue(mem);
        self.gpu.drain_completed_fences(mem);
    }
}
