//! Vulkan windows on a Linux desktop drawn with OpenGL.
//!
//! A Vulkan app hands its window to the compositor as a HOST3D blob in the
//! Venus context's shared memory, and the compositor's VirGL context gives it
//! a type (PIPE_RESOURCE_SET_TYPE). virglrenderer can only wrap such memory
//! through EGL; on CGL it refuses the command, and with it everything the
//! compositor draws from then on. So the blob's id becomes an ordinary
//! texture here, filled from the same shared memory before each VirGL submit.

use super::*;
use crate::virtio_gpu_3d::{Create3dArgs, TypedBlob, VirtioGpu3dBackend};
use std::collections::BTreeSet;
use std::fs::File;
use std::os::fd::{AsRawFd, FromRawFd};
use std::os::raw::c_void;
use std::ptr;

const PIPE_TEXTURE_2D: u32 = 2;
/// VIRGL_RENDERER_BLOB_FD_TYPE_SHM.
const BLOB_FD_TYPE_SHM: u32 = 3;
const BIND_RENDER_TARGET_AND_SAMPLER_VIEW: u32 = 0xa;

/// A blob that became a texture, and its shared memory.
pub(crate) struct ImportedBlob {
    /// The contexts that hold it now. An upload through any other is an
    /// error that ends that context's drawing.
    pub(crate) contexts: BTreeSet<u32>,
    layout: TypedBlob,
    pub(crate) memory: *mut c_void,
    pub(crate) size: usize,
}

// SAFETY: the mapping belongs to the process, not to a thread.
unsafe impl Send for ImportedBlob {}

impl Drop for ImportedBlob {
    fn drop(&mut self) {
        // SAFETY: `memory` is this blob's own mapping of `size` bytes.
        unsafe { libc::munmap(self.memory, self.size) };
    }
}

impl VenusBackend {
    /// `layout` lies within the blob's `size` bytes (`set_blob_type`).
    pub(crate) fn import_blob_as_texture(
        &mut self,
        ctx_id: u32,
        resource_id: u32,
        layout: TypedBlob,
        size: u64,
    ) {
        if !self.imported_blobs.contains_key(&resource_id) {
            // Only shared memory: a VirGL buffer's mapping belongs to GL.
            let Some(file) = export_shared_memory(resource_id, size) else {
                eprintln!("venus: no shared memory for the Vulkan window res={resource_id}");
                return;
            };
            // The guest may be using the renderer's mapping. The unref below
            // leaves that mapping alone, so it moves here.
            let (memory, size) = match self.mapped_resources.remove(&resource_id) {
                Some(mapped) => (mapped.host_ptr.cast(), mapped.size),
                None => match map_shared_memory(&file, size as usize) {
                    Some(memory) => (memory, size as usize),
                    None => return,
                },
            };
            let imported = ImportedBlob {
                contexts: BTreeSet::new(),
                layout,
                memory,
                size,
            };
            self.destroy_resource(resource_id);
            self.create_3d(Create3dArgs {
                resource_id,
                target: PIPE_TEXTURE_2D,
                format: layout.format,
                bind: BIND_RENDER_TARGET_AND_SAMPLER_VIEW,
                width: layout.width,
                height: layout.height,
                depth: 1,
                array_size: 1,
                last_level: 0,
                nr_samples: 0,
                flags: 0,
            });
            self.imported_blobs.insert(resource_id, imported);
        }
        self.ctx_attach_resource(ctx_id, resource_id);
        if let Some(blob) = self.imported_blobs.get_mut(&resource_id) {
            blob.contexts.insert(ctx_id);
        }
    }

    /// Before `ctx_id` draws: what the Vulkan apps have drawn since.
    pub(crate) fn refresh_imported_blobs(&self, ctx_id: u32) {
        for (&resource_id, blob) in &self.imported_blobs {
            if !blob.contexts.contains(&ctx_id) {
                continue;
            }
            let layout = blob.layout;
            let mut area = virgl_box {
                x: 0,
                y: 0,
                z: 0,
                width: layout.width,
                height: layout.height,
                depth: 1,
            };
            let mut source = iovec {
                iov_base: blob.memory,
                iov_len: blob.size,
            };
            // SAFETY: the box, the iovec and the mapping outlive this
            // synchronous upload, which stays inside the iovec.
            let ret = unsafe {
                virgl_renderer_transfer_write_iov(
                    resource_id,
                    ctx_id,
                    0,
                    layout.stride,
                    0,
                    &mut area,
                    layout.offset.into(),
                    &mut source,
                    1,
                )
            };
            if ret != 0 {
                eprintln!("venus: Vulkan window upload res={resource_id} ret={ret}");
            }
        }
    }
}

fn export_shared_memory(resource_id: u32, size: u64) -> Option<File> {
    let (mut fd_type, mut fd) = (0, -1);
    // SAFETY: both out pointers are live locals; a success hands over the fd.
    let file = unsafe {
        if virgl_renderer_resource_export_blob(resource_id, &mut fd_type, &mut fd) != 0 {
            return None;
        }
        File::from_raw_fd(fd)
    };
    let holds_it = fd_type == BLOB_FD_TYPE_SHM && file.metadata().ok()?.len() >= size;
    holds_it.then_some(file)
}

fn map_shared_memory(file: &File, size: usize) -> Option<*mut c_void> {
    // SAFETY: a new mapping of `size` bytes, all within the shared memory.
    let memory = unsafe {
        libc::mmap(
            ptr::null_mut(),
            size,
            libc::PROT_READ,
            libc::MAP_SHARED,
            file.as_raw_fd(),
            0,
        )
    };
    (memory != libc::MAP_FAILED).then_some(memory)
}
