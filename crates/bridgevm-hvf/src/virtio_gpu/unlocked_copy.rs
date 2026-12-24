//! Frame copies without the platform lock. viogpudo kicks the control
//! queue once per command, and each kick is a data-abort exit that holds the
//! platform lock. A full TRANSFER_TO_HOST_2D (guest backing into the
//! resource) or RESOURCE_FLUSH (resource into the scanout, then into the
//! display file) costs about 1 ms at 3456x2234 (Retina slice 1, run 2), all of
//! it under that lock, so the other vCPUs and the HDA tick waited for it.
//!
//! With unlocked copies on, such a command is checked under the lock as
//! before, and its copy becomes a [`GpuCopy`] that owns what it touches: the
//! resource (taken out of the map) and, for a flush, the scanout buffer and
//! the display-file writer. The kicking vCPU takes it before it unlocks
//! ([`VirtioGpu::take_copy`]), runs it in its own view of guest RAM
//! ([`GpuCopy::run`]), locks again and finishes it ([`VirtioGpu::finish_copy`]):
//! the pieces go back, the chain's response and used-ring entry are written
//! and its interrupt is raised, so the guest sees the completion after the
//! copy, as inline. The control and cursor queues do not run while a copy is
//! out; their kicks meanwhile wait in the avail rings, and the finish runs both
//! queues, so commands keep their order and each completes once.
//!
//! The 3D device has two copies, and only while its queue thread runs the
//! control queue (queue_wake.rs), which takes the copy after its pass as the
//! vCPU does after a kick:
//! - the direct publish of a HOST3D blob scanout (scanout.rs
//!   `publish_blob_flush`: the whole 4 MB frame from the blob's host mapping
//!   into the display file at 1280x800), which owns the display-file writer;
//! - a SUBMIT_3D that only copies into guest-backed surfaces
//!   (virtio_gpu_3d/local_resource_copy.rs): the Windows driver's legacy
//!   present and GDI blts. A fenced one gets its renderer fence at the finish.
//!
//! Their blobs stay mapped, since with the queues stopped only a device reset
//! can release them. The renderer's reset frees every mapping, so the copy
//! runs holding the epoch lock and the reset waits for it; a copy from before
//! a reset copies nothing. The device's 2D copies stay inline: its readbacks
//! share the scanout.
//!
//! A device reset while a copy runs clears the queues and resources as
//! always; its finish (from an older reset epoch) then posts nothing and only
//! gives the display-file writer back. While a 2D flush is out, `scanout()`
//! reports the binding with no bytes. Only a vCPU that stops on a fatal error
//! between take and finish drops a copy, which leaves the queues stopped for
//! the rest of that (ending) run. Live VMMs enable this; tests and checkpoints
//! keep the inline copy.

use super::compositor_2d::composite_resource_to_scanout;
use super::scanout_publish::publish_fb_damage;
use super::*;
use crate::fwcfg::GuestMemoryMut;
use crate::virtio_gpu_3d::LocalCopy;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

/// One TRANSFER_TO_HOST_2D, RESOURCE_FLUSH or local SUBMIT_3D whose pixels are
/// copied after the kicking vCPU (or the 3D device's queue thread) drops the
/// platform lock. Run it, then hand it back under the lock to [`VirtioPciGpu::finish_copy`]; its
/// queues stay stopped until then.
#[must_use = "the virtio-gpu queues stay stopped until the copy is finished"]
#[derive(Debug)]
pub struct GpuCopy {
    epoch: u64,
    rect: Rect,
    work: CopyWork,
    ran: bool,
    chain: Option<CopyChain>,
}

#[derive(Debug)]
enum CopyWork {
    /// 2D: `resource` is taken out of the map.
    Transfer {
        resource_id: u32,
        resource: GpuResource,
        offset: u64,
    },
    Flush {
        resource_id: u32,
        resource: GpuResource,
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
        fb_sink: FbSink,
        /// The device's `copy_epoch`, held while reading.
        device_epoch: Arc<Mutex<u64>>,
    },
    /// The 3D device's copy into guest-backed surfaces.
    Local {
        copy: LocalCopy,
        /// The device's `copy_epoch`, held while copying.
        device_epoch: Arc<Mutex<u64>>,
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
    /// Copy the pixels. `mem` is the calling vCPU's view of guest RAM.
    pub fn run(&mut self, mem: &dyn GuestMemoryMut) {
        match &mut self.work {
            CopyWork::Transfer {
                resource, offset, ..
            } => {
                copy_backing_to_resource(mem, resource, self.rect, *offset);
            }
            CopyWork::Flush {
                resource,
                scanout,
                view,
                width,
                height,
                fb_sink,
                ..
            } => {
                if let Some(damage) = composite_resource_to_scanout(
                    scanout, *width, *height, resource, *view, self.rect,
                ) {
                    publish_fb_damage(fb_sink.as_mut(), scanout, *width, *height, damage);
                }
            }
            CopyWork::BlobFlush {
                blob,
                width,
                height,
                fb_sink,
                device_epoch,
            } => {
                // Held through the read: a reset frees the mapping only after it.
                let device_epoch = lock_epoch(device_epoch);
                if *device_epoch == self.epoch {
                    self.rect = write_blob_flush(fb_sink, blob, *width, *height, self.rect);
                }
            }
            CopyWork::Local { copy, device_epoch } => {
                // A reset frees the mappings, and gives the guest its pages back.
                let device_epoch = lock_epoch(device_epoch);
                if *device_epoch == self.epoch {
                    copy.run(mem);
                }
            }
        }
        self.ran = true;
    }
}

impl VirtioGpu {
    /// Whether a copy holds the device's pieces, so neither queue may run.
    pub(crate) fn copy_pending(&self) -> bool {
        !matches!(self.copy, CopyState::Idle)
    }

    fn queue_copy(&mut self, rect: Rect, work: CopyWork) {
        // Commands run only while no copy is out (process_queue).
        debug_assert!(!self.copy_pending());
        self.copy = CopyState::Queued(Box::new(GpuCopy {
            epoch: *lock_epoch(&self.copy_epoch),
            rect,
            work,
            ran: false,
            chain: None,
        }));
    }

    /// Queue the copy of the 2D resource just checked, instead of copying
    /// under the lock. `false` (unlocked copies off, or the 3D device): copy
    /// inline.
    fn queue_resource_copy(
        &mut self,
        resource_id: u32,
        rect: Rect,
        work: impl FnOnce(&mut Self, GpuResource) -> CopyWork,
    ) -> bool {
        if !self.unlocked_copy || self.three_d.has_backend() {
            return false;
        }
        let Some(resource) = self.resources.remove(&resource_id) else {
            return false;
        };
        let work = work(self, resource);
        self.queue_copy(rect, work);
        true
    }

    pub(crate) fn queue_transfer(&mut self, resource_id: u32, rect: Rect, offset: u64) -> bool {
        self.queue_resource_copy(resource_id, rect, |_, resource| CopyWork::Transfer {
            resource_id,
            resource,
            offset,
        })
    }

    pub(crate) fn queue_flush(&mut self, resource_id: u32, rect: Rect) -> bool {
        self.queue_resource_copy(resource_id, rect, |gpu, resource| CopyWork::Flush {
            resource_id,
            resource,
            scanout: std::mem::take(&mut gpu.scanout),
            view: gpu.last_set_scanout_rect,
            width: gpu.width,
            height: gpu.height,
            fb_sink: gpu.fb_sink.take(),
        })
    }

    /// Queue the direct publish of `changed` of `blob`. `false` (unlocked
    /// copies off, or no display file): publish inline.
    pub(crate) fn queue_blob_flush(&mut self, blob: BlobScanout, changed: Rect) -> bool {
        if !self.unlocked_copy {
            return false;
        }
        let Some(fb_sink) = self.fb_sink.take() else {
            return false;
        };
        let work = CopyWork::BlobFlush {
            blob,
            width: self.width,
            height: self.height,
            fb_sink,
            device_epoch: Arc::clone(&self.copy_epoch),
        };
        self.queue_copy(changed, work);
        true
    }

    /// Queue the copy a SUBMIT_3D left for the queue thread.
    pub(crate) fn queue_local_copy(&mut self, copy: LocalCopy) {
        let device_epoch = Arc::clone(&self.copy_epoch);
        // Not part of the scanout.
        let nowhere = Rect {
            x: 0,
            y: 0,
            width: 0,
            height: 0,
        };
        self.queue_copy(nowhere, CopyWork::Local { copy, device_epoch });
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
            match copy.work {
                CopyWork::Transfer { .. } | CopyWork::Local { .. } => {}
                CopyWork::Flush { fb_sink, .. } => self.fb_sink = fb_sink,
                CopyWork::BlobFlush { fb_sink, .. } => self.fb_sink = Some(fb_sink),
            }
            // The writer could have been out with the copy at reset.
            self.invalidate_fb_damage_base();
        } else {
            if !copy.ran {
                copy.run(mem);
            }
            match copy.work {
                CopyWork::Transfer {
                    resource_id,
                    resource,
                    ..
                } => {
                    self.resources.insert(resource_id, resource);
                }
                CopyWork::Flush {
                    resource_id,
                    resource,
                    scanout,
                    fb_sink,
                    ..
                } => {
                    self.resources.insert(resource_id, resource);
                    self.scanout = scanout;
                    self.fb_sink = fb_sink;
                }
                CopyWork::BlobFlush { fb_sink, .. } => {
                    self.fb_sink = Some(fb_sink);
                    self.lag_scanout(copy.rect);
                }
                CopyWork::Local { copy, .. } => self.three_d.finish_local_copy(copy),
            }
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
    /// Live VMMs enable this. The 2D device's kicking vCPU runs its copies. A
    /// device with a 3D backend keeps its 2D copies inline, since its
    /// readbacks share the scanout, and runs its blob flushes and local copies
    /// on its queue thread, so only after [`Self::set_queue_wake`]. Returns
    /// whether it is on.
    pub fn set_unlocked_copy(&mut self, enabled: bool) -> bool {
        let gpu = &mut self.gpu;
        gpu.unlocked_copy = enabled && (!gpu.three_d.has_backend() || gpu.queue_wake.is_some());
        gpu.three_d.unlocked_copy = gpu.unlocked_copy;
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
