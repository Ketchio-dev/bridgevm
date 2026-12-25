//! Capset negotiation: count, GET_CAPSET_INFO, GET_CAPSET.

use super::*;

impl VirtioGpu3d {
    pub fn capset_count(&self) -> u32 {
        self.backend
            .as_ref()
            .map_or(0, |backend| backend.capset_count())
    }

    pub(crate) fn get_capset_info(
        &mut self,
        request: &[u8],
        hdr: CtrlHdr3d,
        out: &mut Vec<u8>,
    ) -> Result<(), u32> {
        let info = read_le_u32(request, 24)
            .and_then(|index| self.backend.as_mut()?.capset_info(index))
            .ok_or(VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER)?;
        response_hdr_into(out, VIRTIO_GPU_RESP_OK_CAPSET_INFO, Some(hdr));
        for field in [info.capset_id, info.max_version, info.max_size, 0] {
            out.extend_from_slice(&field.to_le_bytes());
        }
        Ok(())
    }

    pub(crate) fn get_capset(
        &mut self,
        request: &[u8],
        hdr: CtrlHdr3d,
        out: &mut Vec<u8>,
    ) -> Result<(), u32> {
        let [capset_id, version] = read_words(request, 24)?;
        let capset = self
            .backend
            .as_mut()
            .and_then(|backend| backend.capset(capset_id, version))
            .ok_or(VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER)?;
        response_hdr_into(out, VIRTIO_GPU_RESP_OK_CAPSET, Some(hdr));
        out.extend_from_slice(&capset);
        Ok(())
    }
}
