//! The virtio-gpu queue thread: a 3D guest's control queue runs off the
//! kicking vCPU.
//!
//! viogpu3d kicks the control queue while it holds its ctrl-queue spinlock at
//! DISPATCH_LEVEL, so the commands its kick ran inside the MMIO exit were
//! guest kernel time (0.4 ms a wake against QEMU's 0.02 ms). Now the kick only
//! marks the queue pending and unparks this thread (the library's
//! virtio_gpu/queue_wake.rs), as QEMU's notify only schedules its control
//! bottom half. A pass locks the platform, runs the control queue as the kick
//! did, delivers the fences retired since and takes virtio-gpu's MSI-X; it
//! sends them after unlocking, through the vCPU drains' `deliver_pending_msix`.
//!
//! - The kick's exit takes no platform lock ([`kick_without_lock`]): it
//!   would wait for a pass in progress, and that wait was most of the
//!   kicking thread's guest kernel time.
//! - Wakes coalesce: a kick or fence while one is pending does not unpark
//!   again, and a pass takes every chain the avail ring holds.
//! - A RESOURCE_FLUSH of a HOST3D blob scanout leaves its frame copy (4 MB at
//!   1280x800, ~300 us) to the thread: after the pass it unlocks, sends the
//!   pass's MSI-X, copies in its own view of guest RAM, locks again to finish
//!   the copy (which completes the flush and runs the queue on) and sends that
//!   hold's MSI-X, until no copy is left (the library's unlocked_copy.rs).
//!   All within the gate. `BRIDGEVM_VIRTIO_GPU_UNLOCKED_COPY=0`, or a
//!   checkpoint, keeps the copy under the lock.
//! - The renderer's retired fences wake it too (`fence_done_hook`), not an
//!   exit of vCPU0. It never calls `hv_vcpus_exit` and holds no vCPU handle.
//! - Lock order: it takes its gate, then the platform lock. Under the lock it
//!   waits only on the renderer worker, which never takes either.
//! - Only the 3D device takes it; the 2D device, and firmware on it, keep
//!   kicks inline. `BRIDGEVM_VIRTIO_GPU_QUEUE_THREAD=0` keeps them inline on
//!   the 3D device too.
//! - One per probe process, started outside the reboot loop before any vCPU
//!   runs, so its first pass also takes chains a restored checkpoint left.
//!   The probe drops it, stopping and joining it, after every vCPU stopped
//!   and before guest RAM is unmapped. The reboot arm holds `quiesce()`
//!   across the GIC and platform resets, so an MSI taken in one boot never
//!   lands in the next.
//! - A failed MSI send is counted and its first printed; the thread goes on.

use std::sync::atomic::{AtomicBool, Ordering::SeqCst};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock, PoisonError};
use std::thread::{self, JoinHandle};
use std::time::Instant;

use bridgevm_hvf::fwcfg::GuestMemoryMut;
use bridgevm_hvf::machine;
use bridgevm_hvf::msix::MsixMessage;
use bridgevm_hvf::virtio_gpu::{GpuCopy, VirtioGpuQueueWake};

use crate::gpu_unlocked_copy::configure_gpu_blob_copy;
use crate::{
    deliver_pending_msix, hv_vcpus_exit, lock_platform, raise_vcpu_qos, HoldSite, HvReturn,
    HvVcpuT, MappedRam, VirtPlatform,
};

/// The platform and GIC side of a pass, injectable for tests.
pub(crate) trait QueuePort {
    /// Lock the platform, run the pass and take virtio-gpu's MSI-X into `out`.
    /// `true`: the pass queued a frame copy for [`Self::copy`].
    fn service(&mut self, out: &mut Vec<MsixMessage>) -> bool;
    /// Run that copy unlocked, then lock again to finish it, taking the
    /// MSI-X into `out`. `true`: the queue it ran on queued another.
    fn copy(&mut self, out: &mut Vec<MsixMessage>) -> bool;
    /// After sending the pass's MSI-X, service deferred display work and
    /// return the next pacing deadline, if any.
    fn scanout(&mut self) -> Option<Instant>;
    /// Send one MSI; 0 is success.
    fn send(&mut self, message: MsixMessage) -> HvReturn;
}

/// The probe's port: its platform, its guest RAM mapping, and the GIC.
struct ProbePort<M> {
    platform: Arc<Mutex<VirtPlatform>>,
    memory: M,
    /// The copy the last hold queued, to run once it unlocked.
    copy: Option<GpuCopy>,
    needs_scanout: bool,
}

impl<M: GuestMemoryMut> QueuePort for ProbePort<M> {
    fn service(&mut self, out: &mut Vec<MsixMessage>) -> bool {
        let mut platform = lock_platform(&self.platform, None, 0, HoldSite::GpuQueue);
        self.copy = platform.service_virtio_gpu_queue_taking_msix(&mut self.memory, out);
        self.needs_scanout = platform.has_virtio_gpu_queue_scanout();
        self.copy.is_some()
    }

    fn copy(&mut self, out: &mut Vec<MsixMessage>) -> bool {
        let Some(mut copy) = self.copy.take() else {
            return false;
        };
        copy.run(&self.memory);
        let mut platform = lock_platform(&self.platform, None, 0, HoldSite::GpuQueue);
        self.copy = platform.finish_virtio_gpu_copy_taking_msix(copy, &mut self.memory, out);
        self.needs_scanout = platform.has_virtio_gpu_queue_scanout();
        self.copy.is_some()
    }

    fn scanout(&mut self) -> Option<Instant> {
        if !self.needs_scanout {
            return None;
        }
        lock_platform(&self.platform, None, 0, HoldSite::GpuQueue)
            .service_virtio_gpu_queue_scanout()
    }

    fn send(&mut self, message: MsixMessage) -> HvReturn {
        match deliver_pending_msix(&[message], false) {
            Ok(_) => 0,
            Err(failure) => failure.status,
        }
    }
}

/// The running thread's wake, for the vCPUs' kicks.
static KICK: OnceLock<Arc<VirtioGpuQueueWake>> = OnceLock::new();

/// A vCPU's MMIO write, before it locks the platform: `true` when it was the
/// 3D device's control-queue kick, which only woke the queue thread.
pub(crate) fn kick_without_lock(gpa: u64, value: u64) -> bool {
    KICK.get()
        .is_some_and(|wake| wake.kick_without_lock(gpa, value))
}

#[derive(Default)]
struct Shared {
    stop: AtomicBool,
    gate: Mutex<()>,
}

/// The probe's virtio-gpu queue thread; inert without a 3D device. Dropping
/// it stops and joins the thread, so declare it after the RAM backing.
pub struct GpuQueueThread {
    wake: Option<Arc<VirtioGpuQueueWake>>,
    shared: Arc<Shared>,
    handle: Option<JoinHandle<()>>,
}

impl GpuQueueThread {
    /// `ram`/`len` are the live guest-RAM mapping at `machine::RAM_BASE`.
    pub fn start(platform: &Arc<Mutex<VirtPlatform>>, ram: *mut u8, len: usize) -> Self {
        let wake = Arc::new(VirtioGpuQueueWake::default());
        if std::env::var("BRIDGEVM_VIRTIO_GPU_QUEUE_THREAD").as_deref() == Ok("0") {
            return Self::inert();
        }
        let unlocked = {
            let mut locked = lock_platform(platform, None, 0, HoldSite::GpuQueue);
            if !locked.set_virtio_gpu_queue_wake(Arc::clone(&wake)) {
                return Self::inert();
            }
            configure_gpu_blob_copy(&mut locked)
        };
        println!(
            "virtio-gpu control queue: host thread (a kick only wakes it; \
             BRIDGEVM_VIRTIO_GPU_QUEUE_THREAD=0 runs kicks in the exit); blob flush copies: {}",
            if unlocked {
                "on that thread without the platform lock"
            } else {
                "under the platform lock"
            }
        );
        let _ = KICK.set(Arc::clone(&wake));
        // Publish the group before the queue thread and vCPUs join it.
        crate::frame_workgroup::start(bridgevm_hvf::virtio_gpu::display_refresh_hz());
        let (ram, owner) = (ram as usize, Arc::clone(platform));
        Self::spawn(wake, move || ProbePort {
            platform: owner,
            memory: MappedRam {
                base: machine::RAM_BASE,
                ptr: ram as *mut u8,
                len,
            },
            copy: None,
            needs_scanout: false,
        })
    }

    /// Run passes for `wake` on a new thread; the device already holds it.
    pub(crate) fn spawn<P: QueuePort>(
        wake: Arc<VirtioGpuQueueWake>,
        port: impl FnOnce() -> P + Send + 'static,
    ) -> Self {
        let shared = Arc::new(Shared::default());
        let (thread_wake, thread_shared) = (Arc::clone(&wake), Arc::clone(&shared));
        let handle = thread::Builder::new()
            .name("virtio-gpu-queue".into())
            .spawn(move || {
                thread_wake.register_current_thread();
                raise_vcpu_qos();
                let _membership = crate::frame_workgroup::join();
                run(port(), &thread_wake, &thread_shared);
            })
            .expect("spawn the virtio-gpu queue thread");
        Self {
            wake: Some(wake),
            shared,
            handle: Some(handle),
        }
    }

    fn inert() -> Self {
        Self {
            wake: None,
            shared: Arc::default(),
            handle: None,
        }
    }

    /// What FENCE_DONE_HOOK runs once the renderer forwarded retired fences:
    /// wake this thread, whose pass delivers them, or, without it, make vCPU0
    /// exit so that its pre-run drain does.
    pub fn fence_done_hook(&self, vcpu: HvVcpuT) -> Box<dyn Fn() + Send + Sync> {
        match self.wake.clone() {
            Some(wake) => Box::new(move || wake.wake()),
            // SAFETY: only asks vCPU0, which the probe owns for the run, to
            // leave hv_vcpu_run.
            None => Box::new(move || unsafe {
                hv_vcpus_exit(&vcpu, 1);
            }),
        }
    }

    /// Hold across a guest reset: no pass runs or sends an MSI until the
    /// guard drops, and a pass in progress finishes first.
    pub fn quiesce(&self) -> MutexGuard<'_, ()> {
        self.shared
            .gate
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
    }
}

impl Drop for GpuQueueThread {
    fn drop(&mut self) {
        self.shared.stop.store(true, SeqCst);
        if let Some(handle) = self.handle.take() {
            handle.thread().unpark();
            if handle.join().is_err() {
                eprintln!("virtio-gpu queue thread: panicked");
            }
        }
    }
}

/// A pass at once (a restored checkpoint may have left chains), then one
/// per claimed wake, parked in between, until a stop. A pass's frame copies
/// run before the gate opens.
fn run(mut port: impl QueuePort, wake: &VirtioGpuQueueWake, shared: &Shared) {
    let (mut passes, mut sent) = (0u64, Sent::default());
    let mut messages = Vec::new();
    let mut display_only = false;
    'passes: while !shared.stop.load(SeqCst) {
        let deadline = {
            let _gate = shared.gate.lock().unwrap_or_else(PoisonError::into_inner);
            if !display_only {
                let mut copying = port.service(&mut messages);
                passes += 1;
                crate::frame_workgroup::note_queue_pass();
                loop {
                    sent.send_all(&mut port, &mut messages);
                    if !copying {
                        break;
                    }
                    copying = port.copy(&mut messages);
                }
            }
            // Don't hold fence or flush interrupts behind a framebuffer copy.
            port.scanout()
        };
        display_only = false;
        while !wake.take() {
            if shared.stop.load(SeqCst) {
                break 'passes;
            }
            if let Some(deadline) = deadline {
                let remaining = deadline.saturating_duration_since(Instant::now());
                if remaining.is_zero() {
                    display_only = true;
                    break;
                }
                thread::park_timeout(remaining);
            } else {
                thread::park();
            }
        }
    }
    let Sent { msis, failures } = sent;
    println!(
        "virtio-gpu queue thread: stopped passes={passes} msis={msis} send_failures={failures}"
    );
}

#[derive(Default)]
struct Sent {
    msis: u64,
    failures: u64,
}

impl Sent {
    fn send_all(&mut self, port: &mut impl QueuePort, messages: &mut Vec<MsixMessage>) {
        for message in messages.drain(..) {
            match port.send(message) {
                0 => self.msis += 1,
                status => {
                    if self.failures == 0 {
                        eprintln!(
                            "virtio-gpu queue thread: MSI send failed: status={status:#x} \
                             vector={} address={:#x} data={}",
                            message.vector, message.address, message.data
                        );
                    }
                    self.failures += 1;
                }
            }
        }
    }
}

#[cfg(test)]
#[path = "gpu_queue_thread_tests.rs"]
mod tests;
