#![allow(non_camel_case_types)]
use super::*;

use std::{
    ffi::CString,
    os::raw::{c_int, c_void},
    ptr,
};

use crate::virtio_gpu_3d::{
    CapsetInfo, CompletedFence, Create3dArgs, CreateBlobArgs, MappedBlob, ScanoutMappedBlob,
    ScanoutSource, Submit3dResult, Transfer3dArgs, VirtioGpu3dBackend,
};

pub(crate) fn venus_start_trace_ffi_reject(what: &str, capset_id: u32, version: u32, reason: &str) {
    if crate::virtio_gpu_trace::venus_start_trace_enabled() {
        println!(
            "venus-start: ffi {what} capset_id={capset_id} version={version} REJECT: {reason}"
        );
    }
}

impl VirtioGpu3dBackend for VenusBackend {
    fn capset_count(&self) -> u32 {
        self.capsets.len() as u32
    }

    fn capset_info(&mut self, capset_index: u32) -> Option<CapsetInfo> {
        let info = self.capsets.get(capset_index as usize).copied();
        if crate::virtio_gpu_trace::venus_start_trace_enabled() {
            println!("venus-start: capset_info index={capset_index} -> {info:?}");
        }
        info
    }

    fn capset(&mut self, capset_id: u32, version: u32) -> Option<Vec<u8>> {
        let mut capset = Vec::new();
        self.capset_into(capset_id, version, &mut capset)
            .then_some(capset)
    }

    fn capset_into(&mut self, capset_id: u32, version: u32, out: &mut Vec<u8>) -> bool {
        host_gl::rebind_last_context();
        let Some(CapsetInfo {
            max_version,
            max_size,
            ..
        }) = self.advertised_capset(capset_id)
        else {
            venus_start_trace_ffi_reject("capset_into", capset_id, version, "not advertised");
            return false;
        };
        if version > max_version {
            venus_start_trace_ffi_reject(
                "capset_into",
                capset_id,
                version,
                "version > max_version",
            );
            return false;
        }
        let start = out.len();
        out.resize(start + max_size as usize, 0);
        unsafe {
            virgl_renderer_fill_caps(
                capset_id,
                version,
                out[start..].as_mut_ptr().cast::<c_void>(),
            );
        }
        true
    }

    fn ctx_create(&mut self, ctx_id: u32, context_init: u32, name: &[u8]) -> bool {
        host_gl::rebind_last_context();
        let default_name = format!("bridgevm-{}", self.protocol.label());
        let name = CString::new(name).unwrap_or_else(|_| CString::new(default_name).unwrap());
        let flags = context_init & VIRGL_RENDERER_CONTEXT_FLAG_CAPSET_ID_MASK;
        let neptune = flags == VIRTIO_GPU_CAPSET_NEPTUNE;
        if neptune && self.advertised_capset(VIRTIO_GPU_CAPSET_NEPTUNE).is_none() {
            eprintln!(
                "{}: rejecting Neptune context ctx={ctx_id}: capset 7 is not advertised",
                self.protocol.label()
            );
            return false;
        }
        let ret = unsafe {
            virgl_renderer_context_create_with_flags(
                ctx_id,
                flags,
                name.as_bytes().len() as u32,
                name.as_ptr(),
            )
        };
        if ret == 0 {
            self.contexts.push(ctx_id);
            if neptune
                || is_virgl_capset(flags)
                || (flags == VIRTIO_GPU_CAPSET_VENUS && linux_venus())
            {
                self.fence_capsets.insert(ctx_id, flags);
            }
            self.outstanding_fences.entry(ctx_id).or_default();
            true
        } else {
            eprintln!(
                "{}: context_create_with_flags ctx={ctx_id} ret={ret}",
                self.protocol.label()
            );
            false
        }
    }

    fn ctx_destroy(&mut self, ctx_id: u32) {
        host_gl::rebind_last_context();
        unsafe {
            virgl_renderer_context_destroy(ctx_id);
        }
        self.contexts.retain(|ctx| *ctx != ctx_id);
        self.fence_capsets.remove(&ctx_id);
        self.outstanding_fences.remove(&ctx_id);
    }

    fn ctx_attach_resource(&mut self, ctx_id: u32, resource_id: u32) {
        host_gl::rebind_last_context();
        unsafe {
            virgl_renderer_ctx_attach_resource(ctx_id as c_int, resource_id as c_int);
        }
    }

    fn ctx_detach_resource(&mut self, ctx_id: u32, resource_id: u32) {
        host_gl::rebind_last_context();
        unsafe {
            virgl_renderer_ctx_detach_resource(ctx_id as c_int, resource_id as c_int);
        }
    }

    fn supports_legacy_3d_resources(&self) -> bool {
        true
    }

    fn create_3d(&mut self, args: Create3dArgs) -> bool {
        host_gl::rebind_last_context();
        // Resource creation is not tied to a guest renderer context.  On CGL,
        // the current context is thread-local while a serialized virtio-gpu
        // notification may arrive on any vCPU thread, so make ctx0 current
        // before virglrenderer issues glGenBuffers/glBufferData or texture
        // allocation calls.
        unsafe {
            virgl_renderer_force_ctx_0();
        }
        let mut create = virgl_renderer_resource_create_args {
            handle: args.resource_id,
            target: args.target,
            format: args.format,
            bind: args.bind,
            width: args.width,
            height: args.height,
            depth: args.depth,
            array_size: args.array_size,
            last_level: args.last_level,
            nr_samples: args.nr_samples,
            flags: args.flags,
        };
        let ret = unsafe { virgl_renderer_resource_create(&mut create, ptr::null_mut(), 0) };
        if ret == 0 {
            self.resources.insert(args.resource_id);
        } else {
            eprintln!(
                "{}: resource_create_3d res={} target={} format={} bind={:#x} size={}x{}x{} ret={ret}",
                self.protocol.label(),
                args.resource_id,
                args.target,
                args.format,
                args.bind,
                args.width,
                args.height,
                args.depth
            );
        }
        ret == 0
    }

    fn attach_backing(
        &mut self,
        resource_id: u32,
        host_iovecs: &[crate::virtio_gpu_3d::BlobHostIovec],
    ) -> bool {
        host_gl::rebind_last_context();
        if !self.resources.contains(&resource_id)
            || self.resource_iovecs.contains_key(&resource_id)
            || host_iovecs.is_empty()
        {
            return false;
        }
        let iovecs = host_iovecs
            .iter()
            .map(|entry| iovec {
                iov_base: entry.host_ptr.cast::<c_void>(),
                iov_len: entry.len,
            })
            .collect::<Vec<_>>();
        self.resource_iovecs.insert(resource_id, iovecs);
        let stored = self.resource_iovecs.get_mut(&resource_id).unwrap();
        let ret = unsafe {
            virgl_renderer_resource_attach_iov(
                resource_id as c_int,
                stored.as_mut_ptr(),
                stored.len() as c_int,
            )
        };
        if ret != 0 {
            self.resource_iovecs.remove(&resource_id);
            eprintln!(
                "{}: resource_attach_iov res={resource_id} count={} ret={ret}",
                self.protocol.label(),
                host_iovecs.len()
            );
        }
        ret == 0
    }

    fn detach_backing(&mut self, resource_id: u32) -> bool {
        host_gl::rebind_last_context();
        if !self.resource_iovecs.contains_key(&resource_id) {
            return false;
        }
        let mut detached = ptr::null_mut();
        let mut count = 0;
        unsafe {
            virgl_renderer_resource_detach_iov(resource_id as c_int, &mut detached, &mut count);
        }
        self.resource_iovecs.remove(&resource_id);
        true
    }

    fn transfer_3d(&mut self, args: Transfer3dArgs, to_host: bool) -> bool {
        host_gl::rebind_last_context();
        let mut transfer_box = virgl_box {
            x: args.x,
            y: args.y,
            z: args.z,
            width: args.width,
            height: args.height,
            depth: args.depth,
        };
        let ret = unsafe {
            if to_host {
                virgl_renderer_transfer_write_iov(
                    args.resource_id,
                    args.ctx_id,
                    args.level as c_int,
                    args.stride,
                    args.layer_stride,
                    &mut transfer_box,
                    args.offset,
                    ptr::null_mut(),
                    0,
                )
            } else {
                virgl_renderer_transfer_read_iov(
                    args.resource_id,
                    args.ctx_id,
                    args.level,
                    args.stride,
                    args.layer_stride,
                    &mut transfer_box,
                    args.offset,
                    ptr::null_mut(),
                    0,
                )
            }
        };
        if ret != 0 {
            eprintln!(
                "{}: transfer_3d direction={} ctx={} res={} level={} box={}x{}x{}@{},{},{} ret={ret}",
                self.protocol.label(),
                if to_host { "to-host" } else { "from-host" },
                args.ctx_id,
                args.resource_id,
                args.level,
                args.width,
                args.height,
                args.depth,
                args.x,
                args.y,
                args.z
            );
        }
        ret == 0
    }

    fn submit_3d(&mut self, ctx_id: u32, cmdbuf: &[u8]) -> Submit3dResult {
        self.submit_renderer_command(ctx_id, cmdbuf)
    }

    fn create_blob(&mut self, args: CreateBlobArgs<'_>) -> bool {
        host_gl::rebind_last_context();
        let iovecs = args
            .iovecs
            .iter()
            .map(|entry| iovec {
                iov_base: entry.host_ptr.cast::<c_void>(),
                iov_len: entry.len,
            })
            .collect::<Vec<_>>();
        if !iovecs.is_empty() {
            self.resource_iovecs.insert(args.resource_id, iovecs);
        }
        let (iovecs, num_iovs) = self
            .resource_iovecs
            .get(&args.resource_id)
            .map_or((ptr::null(), 0), |iovecs| {
                (iovecs.as_ptr(), iovecs.len() as u32)
            });
        let create = virgl_renderer_resource_create_blob_args {
            res_handle: args.resource_id,
            ctx_id: args.ctx_id,
            blob_mem: args.blob_mem,
            blob_flags: args.blob_flags,
            blob_id: args.blob_id,
            size: args.size,
            iovecs,
            num_iovs,
        };
        let ret = unsafe { virgl_renderer_resource_create_blob(&create) };
        if ret != 0 {
            self.resource_iovecs.remove(&args.resource_id);
            eprintln!(
                "{}: resource_create_blob ctx={} res={} blob_mem={} blob_id={} size={} ret={ret}",
                self.protocol.label(),
                args.ctx_id,
                args.resource_id,
                args.blob_mem,
                args.blob_id,
                args.size
            );
        }
        if ret == 0 {
            self.resources.insert(args.resource_id);
        }
        ret == 0
    }

    fn map_blob(&mut self, resource_id: u32) -> Option<MappedBlob> {
        host_gl::rebind_last_context();
        let mapped = self.map_resource_ref(resource_id)?;
        let map_info = match mapped.map_info {
            Ok(info) => info,
            Err(error) => {
                self.unmap_resource_ref(resource_id);
                eprintln!(
                    "{}: resource_get_map_info res={resource_id} ret={error}",
                    self.protocol.label()
                );
                return None;
            }
        };
        Some(MappedBlob {
            host_ptr: mapped.host_ptr,
            size: mapped.size,
            map_info,
        })
    }

    fn unmap_blob(&mut self, resource_id: u32) {
        host_gl::rebind_last_context();
        self.unmap_resource_ref(resource_id);
    }

    fn scanout_map(&mut self, resource_id: u32) -> Option<ScanoutMappedBlob> {
        host_gl::rebind_last_context();
        let mapped = self.map_resource_ref(resource_id)?;
        Some(ScanoutMappedBlob {
            host_ptr: mapped.host_ptr.cast_const(),
            size: mapped.size,
        })
    }

    fn scanout_unmap(&mut self, resource_id: u32) {
        host_gl::rebind_last_context();
        self.unmap_resource_ref(resource_id);
    }

    fn scanout_read_box(
        &mut self,
        resource_id: u32,
        source: ScanoutSource,
        out: &mut [u8],
    ) -> bool {
        let (width, height) = (source.width, source.height);
        host_gl::rebind_last_context();
        let Some(required) = (width as usize)
            .checked_mul(height as usize)
            .and_then(|pixels| pixels.checked_mul(4))
        else {
            return false;
        };
        if out.len() < required {
            return false;
        }
        // vrend handles Y orientation from the resource flags. The iovec
        // remains packed at offset zero regardless of the resource origin.
        let mut transfer_box = virgl_box {
            x: source.x,
            y: source.y,
            z: 0,
            width,
            height,
            depth: 1,
        };
        let mut iov = iovec {
            iov_base: out.as_mut_ptr().cast(),
            iov_len: required,
        };
        // scanout_read is only used for legacy RESOURCE_CREATE_3D objects;
        // select vrend's CGL context even when the same renderer instance also
        // hosts Venus blob resources.
        unsafe { virgl_renderer_force_ctx_0() };
        let ret = unsafe {
            virgl_renderer_transfer_read_iov(
                resource_id,
                0,
                0,
                width.saturating_mul(4),
                width.saturating_mul(height).saturating_mul(4),
                &mut transfer_box,
                0,
                &mut iov,
                1,
            )
        };
        if ret != 0 {
            eprintln!(
                "{}: scanout_read res={resource_id} size={width}x{height} ret={ret}",
                self.protocol.label()
            );
        }
        ret == 0
    }

    fn scanout_blit_iosurface(&mut self, resource_id: u32, width: u32, height: u32) -> Option<u32> {
        let blit = renderer_extensions().scanout_blit?;
        host_gl::rebind_last_context();
        // Same ctx0/CGL discipline as scanout_read: the blit runs in vrend's
        // GL context on whichever vCPU thread services the flush.
        unsafe { virgl_renderer_force_ctx_0() };
        let mut surface_id: u32 = 0;
        let ret = unsafe { blit(resource_id, width, height, &mut surface_id) };
        (ret == 0).then_some(surface_id)
    }

    fn scanout_iosurface_checksum(&mut self) -> Option<u64> {
        let read = renderer_extensions().scanout_checksum?;
        host_gl::rebind_last_context();
        unsafe { virgl_renderer_force_ctx_0() };
        let mut checksum: u64 = 0;
        let ret = unsafe { read(&mut checksum) };
        (ret == 0).then_some(checksum)
    }

    fn scanout_iosurface_dump(&mut self, path: &std::path::Path) -> bool {
        let Some(dump) = renderer_extensions().scanout_dump else {
            return false;
        };
        host_gl::rebind_last_context();
        let Ok(cpath) = std::ffi::CString::new(path.as_os_str().as_encoded_bytes()) else {
            return false;
        };
        unsafe { virgl_renderer_force_ctx_0() };
        unsafe { dump(cpath.as_ptr()) == 0 }
    }

    fn destroy_resource(&mut self, resource_id: u32) {
        host_gl::rebind_last_context();
        while self.mapped_resources.contains_key(&resource_id) {
            self.unmap_resource_ref(resource_id);
        }
        // Resource destruction is global too and may delete a shared GL object.
        // Rebind ctx0 for the same thread-local CGL reason as create_3d().
        unsafe {
            virgl_renderer_force_ctx_0();
        }
        unsafe {
            virgl_renderer_resource_unref(resource_id);
        }
        self.resource_iovecs.remove(&resource_id);
        self.resources.remove(&resource_id);
    }

    fn create_fence(&mut self, ctx_id: u32, ring_idx: u8, fence_id: u64) -> bool {
        host_gl::rebind_last_context();
        let capset = self.fence_capsets.get(&ctx_id).copied().unwrap_or_default();
        if !fence_ring_allowed(ring_idx, capset) {
            eprintln!(
                "{}: rejecting unbound fence ring ctx={ctx_id} ring={ring_idx} fence={fence_id}",
                self.protocol.label()
            );
            return false;
        }
        // vrend puts the GL fence and its flush in whichever context is
        // current. A renderer poll since the context's last submit leaves ctx0
        // current: the fence then retires with the drawing still unflushed, and
        // scanout reads the old frame. An empty submit only makes the fence's
        // own context current.
        if is_virgl_capset(capset) && !self.submit_renderer_command(ctx_id, &[]).accepted {
            return false;
        }
        let ret =
            unsafe { virgl_renderer_context_create_fence(ctx_id, 0, ring_idx.into(), fence_id) };
        if ret != 0 {
            eprintln!(
                "{}: context_create_fence ctx={ctx_id} ring={ring_idx} fence={fence_id} ret={ret}",
                self.protocol.label()
            );
        }
        if ret == 0 {
            *self.outstanding_fences.entry(ctx_id).or_default() += 1;
        }
        ret == 0
    }

    fn poll_fences(&mut self) {
        host_gl::rebind_last_context();
        // Passive stall accounting: observe the gap since the previous poll
        // before doing any renderer work, so a long gap is attributed to the
        // interval that actually elapsed. Never routed through trace_sample(),
        // which would drop late records.
        let now = std::time::Instant::now();
        let since_last = self
            .last_poll_at
            .map(|last| now.saturating_duration_since(last));
        self.last_poll_at = Some(now);
        let outstanding = self.outstanding_fences.values().sum::<usize>();
        if let Some(record) = self.poll_stall.observe_poll(
            since_last,
            DEFAULT_STALL_THRESHOLD,
            self.contexts.len(),
            outstanding,
        ) {
            eprintln!("{}", record.format(self.protocol.label()));
        }
        // Feed the timer-sampled watchdog too: it reports the case the
        // passive detector structurally cannot -- polling stopping outright.
        self.poll_watchdog
            .observe_poll(self.contexts.len(), outstanding);
        // Retires VirGL (vrend) fences and advances their queries, so it is
        // not gated on outstanding fences. Venus and Neptune fences retire on
        // the renderer's sync threads (VIRGL_RENDERER_ASYNC_FENCE_CB).
        unsafe {
            virgl_renderer_poll();
        }
    }

    fn drain_completed_fences_into(&mut self, out: &mut Vec<CompletedFence>) {
        let start = out.len();
        out.append(&mut self.shared.lock().unwrap().completed);
        for fence in &out[start..] {
            if let Some(outstanding) = self.outstanding_fences.get_mut(&fence.ctx_id) {
                *outstanding = outstanding.saturating_sub(1);
            }
        }
    }

    fn reset(&mut self) {
        host_gl::rebind_last_context();
        self.resource_ids_scratch.clear();
        self.resource_ids_scratch
            .extend(self.mapped_resources.keys().copied());
        let mut resource_ids = std::mem::take(&mut self.resource_ids_scratch);
        for resource_id in resource_ids.drain(..) {
            while self.mapped_resources.contains_key(&resource_id) {
                self.unmap_resource_ref(resource_id);
            }
        }
        self.resource_ids_scratch = resource_ids;
        self.resource_ids_scratch.clear();
        self.resource_ids_scratch
            .extend(self.resources.iter().copied());
        let mut resource_ids = std::mem::take(&mut self.resource_ids_scratch);
        for resource_id in resource_ids.drain(..) {
            unsafe {
                virgl_renderer_resource_unref(resource_id);
            }
            self.resource_iovecs.remove(&resource_id);
        }
        self.resource_ids_scratch = resource_ids;
        self.resources.clear();
        for ctx_id in std::mem::take(&mut self.contexts) {
            unsafe {
                virgl_renderer_context_destroy(ctx_id);
            }
        }
        self.fence_capsets.clear();
        self.outstanding_fences.clear();
        self.shared.lock().unwrap().completed.clear();
    }
}
