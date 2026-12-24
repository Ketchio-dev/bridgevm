//! Frame copies without the platform lock. viogpudo kicks the control
//! queue once per command, and each kick is a data-abort exit that holds the
//! platform lock. A full TRANSFER_TO_HOST_2D (guest backing into the
//! resource) or RESOURCE_FLUSH (resource into the scanout, then into the
//! display file) costs about 1 ms at 3456x2234 (Retina slice 1, run 2), all of
//! it under that lock, so the other vCPUs and the HDA tick waited for it.
//!
//! Such a command is checked under the lock, and its copy becomes a
//! [`GpuCopy`] that owns what it touches: the resource (taken out of the map)
//! and, for a flush, the scanout buffer and the display-file writer. With
//! unlocked copies off it runs at once ([`VirtioGpu::start_copy`]). With them
//! on, the kicking vCPU takes it before it unlocks
//! ([`VirtioGpu::take_copy`]), runs it in its own view of guest RAM
//! ([`GpuCopy::run`]), locks again and finishes it ([`VirtioGpu::finish_copy`]):
//! the pieces go back, the chain's response and used-ring entry are written
//! and its interrupt is raised, so the guest sees the completion after the
//! copy, as inline. The control and cursor queues do not run while a copy is
//! out; their kicks meanwhile wait in the avail rings, and the finish runs both
//! queues, so commands keep their order and each completes once.
//!
//! The 3D device's copies run on its queue thread (queue_wake.rs), which takes
//! the copy after its pass as the vCPU does after a kick. Besides the 2D ones:
//! - the direct publish of a HOST3D blob scanout (scanout.rs
//!   `publish_blob_flush`: the whole 4 MB frame from the blob's host mapping
//!   into the display file at 1280x800), which owns the display-file writer;
//! - a SUBMIT_3D that only copies into guest-backed surfaces
//!   (virtio_gpu_3d/local_resource_copy.rs): the Windows driver's legacy
//!   present and GDI blts. A fenced one gets its renderer fence at the finish;
//! - the flush of a guest-backed 3D scanout, Windows' primary.
//!
//! Blobs stay mapped, since with the queues stopped only a device reset can
//! release them. The renderer's reset frees every mapping, and the guest may
//! reuse its pages, so a copy runs holding the epoch lock and the reset waits
//! for it; a copy from before a reset copies nothing. A renderer readback also
//! writes the scanout, but only one of the resource bound since it started, so
//! never while a flush of another holds it.
//!
//! A device reset while a copy runs clears the queues and resources as
//! always; its finish (from an older reset epoch) then posts nothing and only
//! gives the display-file writer back. While a flush holds the scanout, `scanout()`
//! reports the binding with no bytes. Only a vCPU that stops on a fatal error
//! between take and finish drops a copy, which leaves the queues stopped for
//! the rest of that (ending) run. Live VMMs enable this; tests and checkpoints
//! keep the inline copy.

use super::compositor_2d::composite_resource_to_scanout;
use super::scanout::write_blob_flush;
use super::scanout_publish::publish_fb_damage;
use super::*;
use crate::fwcfg::GuestMemoryMut;
use crate::virtio_gpu_3d::{Create3dArgs, LocalCopy};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

/// One TRANSFER_TO_HOST_2D, RESOURCE_FLUSH or local SUBMIT_3D whose pixels are
/// copied after the kicking vCPU (or the 3D device's queue thread) drops the
/// platform lock. Run it, then hand it back under the lock to [`VirtioPciGpu::finish_copy`]; its
/// queues stay stopped until then.
#[must_use = "the virtio-gpu queues stay stopped until the copy is finished"]
#[derive(Debug)]
pub struct GpuCopy {
    epoch: u64,
    /// The device's `copy_epoch`, held while copying.
    device_epoch: Arc<Mutex<u64>>,
    /// What the command covers; a run flush leaves what it changed on screen.
    rect: Rect,
    work: CopyWork,
    ran: bool,
    chain: Option<CopyChain>,
}

#[derive(Debug)]
pub(crate) enum CopyWork {
    /// 2D: `resource` is taken out of the map.
    Transfer {
        resource_id: u32,
        resource: GpuResource,
        offset: u64,
    },
    Flush {
        resource_id: u32,
        source: FlushSource,
        scanout: Vec<u8>,
        view: Option<Rect>,
        width: u32,
        height: u32,
        fb_sink: Option<FbSink>,
    },
    /// The 3D device's `rect` of the bound, still mapped `blob` into the
    /// display file; the run widens `rect` to what it wrote.
    BlobFlush {
        blob: BlobScanout,
        width: u32,
        height: u32,
        fb_sink: Option<FbSink>,
    },
    /// The 3D device's copy into guest-backed surfaces.
    Local(LocalCopy),
}

#[derive(Debug)]
pub(crate) enum FlushSource {
    /// 2D, taken out of the map.
    Resource(GpuResource),
    /// A 3D resource that lives in guest memory.
    Guest {
        info: Create3dArgs,
        backing: Arc<Vec<BackingEntry>>,
        took: Duration,
    },
}

/// The control-queue chain the copy completes.
#[derive(Debug)]
struct CopyChain {
    queue: VirtioGpuQueue,
    head: u16,
    hdr: CtrlHdr,
    descs: Vec<Descriptor>,
    response: Vec<u8>,
}

/// A guest-memory blt or flush up to this size (128x128 pixels) is copied under
/// the lock: a few microseconds, about what a second hold and an interrupt of
/// its own would cost. Reasoned from the 4 MB frame copy's 271 us, not measured.
const SMALL_COPY_BYTES: u64 = 64 << 10;

impl CopyWork {
    fn is_small(&self, rect: Rect) -> bool {
        let bytes = match self {
            Self::Local(copy) => copy.bytes(),
            Self::Flush {
                source: FlushSource::Guest { .. },
                width,
                height,
                ..
            } => u64::from(rect.width.min(*width)) * u64::from(rect.height.min(*height)) * 4,
            _ => return false,
        };
        bytes <= SMALL_COPY_BYTES
    }
}

/// Whether a copy holds the device's pieces.
#[derive(Debug, Default)]
pub(crate) enum CopyState {
    #[default]
    Idle,
    /// Queued by the command just handled, for the vCPU to take.
    Queued(Box<GpuCopy>),
    /// Taken: the vCPU is copying.
    Running,
}

pub(crate) fn lock_epoch(epoch: &Mutex<u64>) -> MutexGuard<'_, u64> {
    epoch.lock().unwrap_or_else(PoisonError::into_inner)
}

impl GpuCopy {
    /// Copy the pixels. `mem` is the calling thread's view of guest RAM.
    pub fn run(&mut self, mem: &dyn GuestMemoryMut) {
        self.ran = true;
        // Held through the copy: a reset frees what it reads only after it.
        let device_epoch = lock_epoch(&self.device_epoch);
        if *device_epoch != self.epoch {
            return;
        }
        match &mut self.work {
            CopyWork::Transfer {
                resource, offset, ..
            } => {
                copy_backing_to_resource(mem, resource, self.rect, *offset);
            }
            CopyWork::Flush {
                source,
                scanout,
                view,
                width,
                height,
                fb_sink,
                ..
            } => {
                let (width, height) = (*width, *height);
                let damage = match source {
                    FlushSource::Resource(resource) => composite_resource_to_scanout(
                        scanout, width, height, resource, *view, self.rect,
                    ),
                    FlushSource::Guest {
                        info,
                        backing,
                        took,
                    } => {
                        let started = Instant::now();
                        let view = view.unwrap_or(full_rect(info.width, info.height));
                        let damage = composite_local_3d_to_scanout(
                            mem, backing, *info, scanout, width, height, view, self.rect,
                        );
                        *took = started.elapsed();
                        damage
                    }
                };
                if let Some(damage) = damage {
                    publish_fb_damage(fb_sink.as_mut(), scanout, width, height, damage);
                }
                self.rect = damage.unwrap_or(full_rect(0, 0));
            }
            CopyWork::BlobFlush {
                blob,
                width,
                height,
                fb_sink,
            } => {
                if let Some(sink) = fb_sink {
                    self.rect = write_blob_flush(sink, blob, *width, *height, self.rect);
                }
            }
            CopyWork::Local(copy) => copy.run(mem),
        }
    }
}

impl VirtioGpu {
    /// Whether a copy holds the device's pieces, so neither queue may run.
    pub(crate) fn copy_pending(&self) -> bool {
        !matches!(self.copy, CopyState::Idle)
    }

    /// Copy `rect` as `work` says: once the platform unlocks when unlocked
    /// copies are on and it is worth it, else now.
    pub(crate) fn start_copy(&mut self, rect: Rect, work: CopyWork, mem: &dyn GuestMemoryMut) {
        // Commands run only while no copy is out (process_queue).
        debug_assert!(!self.copy_pending());
        let unlocked = self.unlocked_copy && !work.is_small(rect);
        let mut copy = GpuCopy {
            epoch: *lock_epoch(&self.copy_epoch),
            device_epoch: Arc::clone(&self.copy_epoch),
            rect,
            work,
            ran: false,
            chain: None,
        };
        if unlocked {
            self.copy = CopyState::Queued(Box::new(copy));
        } else {
            copy.run(mem);
            self.put_back(copy.rect, copy.work);
        }
    }

    /// Start the flush of the bound `resource_id` from `source`.
    pub(crate) fn start_flush(
        &mut self,
        resource_id: u32,
        source: FlushSource,
        rect: Rect,
        mem: &dyn GuestMemoryMut,
    ) {
        let work = CopyWork::Flush {
            resource_id,
            source,
            scanout: std::mem::take(&mut self.scanout),
            view: self.last_set_scanout_rect,
            width: self.width,
            height: self.height,
            fb_sink: self.fb_sink.take(),
        };
        self.start_copy(rect, work, mem);
    }

    /// The device's pieces come back from a copy that ran.
    fn put_back(&mut self, rect: Rect, work: CopyWork) {
        match work {
            CopyWork::Transfer {
                resource_id,
                resource,
                ..
            } => {
                self.resources.insert(resource_id, resource);
            }
            CopyWork::Flush {
                resource_id,
                source,
                scanout,
                fb_sink,
                ..
            } => {
                self.scanout = scanout;
                self.fb_sink = fb_sink;
                match source {
                    FlushSource::Resource(resource) => {
                        self.resources.insert(resource_id, resource);
                    }
                    FlushSource::Guest { took, .. } => {
                        self.record_guest_backing_flush(resource_id, rect, took);
                    }
                }
            }
            CopyWork::BlobFlush { fb_sink, .. } => {
                self.fb_sink = fb_sink;
                self.lag_scanout(rect);
            }
            CopyWork::Local(copy) => self.three_d.finish_local_copy(copy),
        }
    }

    /// The chain whose command queued a copy completes with it. `false`: the
    /// command queued none, so the chain completes now.
    pub(crate) fn defer_chain_to_copy(
        &mut self,
        queue: &VirtioGpuQueue,
        head: u16,
        hdr: CtrlHdr,
        descs: &mut Vec<Descriptor>,
        response: &mut Vec<u8>,
    ) -> bool {
        let CopyState::Queued(copy) = &mut self.copy else {
            return false;
        };
        debug_assert!(copy.chain.is_none());
        copy.chain = Some(CopyChain {
            queue: *queue,
            head,
            hdr,
            descs: std::mem::take(descs),
            response: std::mem::take(response),
        });
        true
    }

    /// The copy the last kick queued, for the vCPU to run once it unlocks.
    pub(crate) fn take_copy(&mut self) -> Option<GpuCopy> {
        match std::mem::replace(&mut self.copy, CopyState::Running) {
            CopyState::Queued(copy) => Some(*copy),
            other => {
                self.copy = other;
                None
            }
        }
    }

    /// Under the lock again: put the copy's pieces back, complete its chain
    /// and run the queues, whose kicks waited for it. A copy from before a
    /// device reset only gives the display-file writer back. A copy not run
    /// yet runs here, under the lock.
    pub(crate) fn finish_copy(&mut self, mut copy: GpuCopy, mem: &mut dyn GuestMemoryMut) {
        debug_assert!(matches!(self.copy, CopyState::Running));
        self.copy = CopyState::Idle;
        if copy.epoch != *lock_epoch(&self.copy_epoch) {
            if let CopyWork::Flush { fb_sink, .. } | CopyWork::BlobFlush { fb_sink, .. } = copy.work
            {
                self.fb_sink = fb_sink;
            }
            // The writer could have been out with the copy at reset.
            self.invalidate_fb_damage_base();
        } else {
            if !copy.ran {
                copy.run(mem);
            }
            self.put_back(copy.rect, copy.work);
            if let Some(mut chain) = copy.chain {
                let (queue, head, hdr) = (&chain.queue, chain.head, chain.hdr);
                if !self.park_on_fence(queue, head, hdr, &mut chain.descs, &mut chain.response) {
                    let used_len = Self::scatter_write(mem, &chain.descs, &chain.response);
                    Self::write_used(mem, &chain.queue, chain.head, used_len);
                    self.pci.mark_queue_interrupt(QUEUE_CONTROL);
                    self.recycle_parked_response_buffers(chain.descs, chain.response);
                }
            }
        }
        self.process_control_queue(mem);
        self.process_cursor_queue(mem);
    }
}

impl VirtioPciGpu {
    /// Live VMMs enable this. The 2D device's kicking vCPU runs its copies, a
    /// 3D device's queue thread its own, so only after
    /// [`Self::set_queue_wake`]. Returns whether it is on.
    pub fn set_unlocked_copy(&mut self, enabled: bool) -> bool {
        let gpu = &mut self.gpu;
        gpu.unlocked_copy = enabled && (!gpu.three_d.has_backend() || gpu.queue_wake.is_some());
        gpu.unlocked_copy
    }

    /// See [`VirtioGpu::take_copy`].
    pub fn take_copy(&mut self) -> Option<GpuCopy> {
        self.gpu.take_copy()
    }

    /// See [`VirtioGpu::finish_copy`]; the caller flushes the MSI-X.
    pub fn finish_copy(&mut self, copy: GpuCopy, mem: &mut dyn GuestMemoryMut) {
        self.gpu.finish_copy(copy, mem);
        self.gpu.drain_completed_fences(mem);
    }
}
