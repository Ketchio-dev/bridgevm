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
//!
//! The kick's exit need not take the platform lock either: while the guest
//! decodes the notify register, the platform keeps its address here
//! ([`VirtioGpuQueueWake::kick_without_lock`]), so a vCPU no longer waits for
//! the queue thread's pass to finish before it can kick again.

use super::*;
use crate::fwcfg::GuestMemoryMut;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering::Relaxed, Ordering::SeqCst};
use std::sync::{Arc, OnceLock};
use std::thread::{self, Thread};

/// Kicks waiting for the queue thread, readable without the platform lock.
#[derive(Debug, Default)]
pub struct VirtioGpuQueueWake {
    pending: AtomicBool,
    waiter: OnceLock<Thread>,
    /// The control queue's notify register's guest address, 0 while the
    /// guest does not decode it.
    control_notify: AtomicU64,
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

    /// A vCPU's MMIO write of `value` to `gpa`, before it locks the platform:
    /// `true`, having woken the thread, when it is the control queue's kick,
    /// which needs nothing else. Any other write is the caller's to dispatch.
    pub fn kick_without_lock(&self, gpa: u64, value: u64) -> bool {
        let at = self.control_notify.load(Relaxed);
        // The register takes the queue index as its value (virtio_pci.rs).
        if at == 0 || gpa != at || value as u16 != QUEUE_CONTROL as u16 {
            return false;
        }
        self.wake();
        true
    }

    /// Where the guest decodes the control queue's notify register now.
    pub(crate) fn set_control_notify(&self, gpa: Option<u64>) {
        self.control_notify.store(gpa.unwrap_or(0), Relaxed);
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

    pub(crate) fn queue_wake(&self) -> Option<&VirtioGpuQueueWake> {
        self.gpu.queue_wake.as_deref()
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
