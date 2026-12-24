//! Blob resource creation, iovec resolution, and backing bookkeeping.

use super::*;
use crate::fwcfg::GuestMemoryMut;

pub(crate) fn resolve_blob_iovecs_into(
    mem: &dyn GuestMemoryMut,
    backing: &[BlobMemEntry],
    out: &mut Vec<BlobHostIovec>,
) -> bool {
    let start = out.len();
    out.reserve(backing.len());
    for entry in backing {
        let len = entry.len as usize;
        let host_ptr = mem.host_ptr(entry.addr, len);
        let Some(host_ptr) = host_ptr.filter(|ptr| !ptr.is_null()) else {
            out.truncate(start);
            return false;
        };
        out.push(BlobHostIovec { host_ptr, len });
    }
    true
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct BlobMemEntry {
    pub addr: u64,
    pub len: u32,
}

/// The `count` struct virtio_gpu_mem_entry at the start of `bytes`.
pub(crate) fn read_mem_entries(bytes: &[u8], count: u32) -> Option<Vec<BlobMemEntry>> {
    let bytes = bytes.get(..(count as usize).checked_mul(MEM_ENTRY_LEN)?)?;
    let entry = |entry: &[u8]| BlobMemEntry {
        addr: u64::from_le_bytes(entry[..8].try_into().unwrap()),
        len: u32::from_le_bytes(entry[8..12].try_into().unwrap()),
    };
    Some(bytes.chunks_exact(MEM_ENTRY_LEN).map(entry).collect())
}

#[derive(Debug, Clone, Copy)]
pub(crate) struct BlobResourceInfoRef<'a> {
    pub blob_mem: u32,
    pub size: u64,
    pub backing: &'a [BlobMemEntry],
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct BlobResource {
    pub(crate) blob_mem: u32,
    pub(crate) size: u64,
    pub(crate) mapped: Option<(u64, usize)>,
    pub(crate) backing: Vec<BlobMemEntry>,
}

impl VirtioGpu3d {
    pub(crate) fn blob_resource_info_ref(
        &self,
        resource_id: u32,
    ) -> Option<BlobResourceInfoRef<'_>> {
        let resource = self.blob_resources.get(&resource_id)?;
        Some(BlobResourceInfoRef {
            blob_mem: resource.blob_mem,
            size: resource.size,
            backing: &resource.backing,
        })
    }

    pub(crate) fn resource_create_blob(
        &mut self,
        mem: Option<&dyn GuestMemoryMut>,
        request: &[u8],
        hdr: CtrlHdr3d,
    ) -> Result<(), u32> {
        let [resource_id, blob_mem, blob_flags, nr_entries] = read_words(request, 24)?;
        let (Some(blob_id), Some(size)) = (read_le_u64(request, 40), read_le_u64(request, 48))
        else {
            return Err(VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER);
        };
        // Ids are unique across 2D, 3D and blob resources, as for RESOURCE_CREATE_3D.
        if resource_id == 0
            || size == 0
            || self.resource_exists(resource_id)
            || !matches!(
                blob_mem,
                VIRTIO_GPU_BLOB_MEM_HOST3D | VIRTIO_GPU_BLOB_MEM_GUEST
            )
        {
            return Err(VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER);
        }
        let backing = read_mem_entries(&request[RESOURCE_CREATE_BLOB_LEN..], nr_entries)
            .ok_or(VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER)?;
        let Some(backend) = self.backend.as_mut() else {
            return Err(VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER);
        };
        self.host_iovecs_scratch.clear();
        if blob_mem == VIRTIO_GPU_BLOB_MEM_GUEST
            && !mem.is_some_and(|mem| {
                resolve_blob_iovecs_into(mem, &backing, &mut self.host_iovecs_scratch)
            })
        {
            return Err(VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER);
        }
        let created = backend.create_blob(CreateBlobArgs {
            ctx_id: hdr.ctx_id,
            resource_id,
            blob_mem,
            blob_flags,
            blob_id,
            size,
            iovecs: &self.host_iovecs_scratch,
        });
        self.host_iovecs_scratch.clear();
        if !created {
            return Err(VIRTIO_GPU_RESP_ERR_UNSPEC);
        }
        self.blob_resources.insert(
            resource_id,
            BlobResource {
                blob_mem,
                size,
                mapped: None,
                backing,
            },
        );
        Ok(())
    }
}
