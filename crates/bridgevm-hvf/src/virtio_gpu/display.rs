//! Display topology: GET_DISPLAY_INFO, host-driven resolution change, EDID generation.

use super::*;

pub(crate) mod edid;
pub(crate) use edid::*;

/// virtio-gpu config `events_read` bit: the host changed the scanout layout
/// (resolution), so the guest should re-query GET_DISPLAY_INFO/GET_EDID.
pub(crate) const VIRTIO_GPU_EVENT_DISPLAY: u32 = 1 << 0;

/// Largest scanout the resize path accepts, matching the EDID/mode range the
/// viogpu3d driver advertises. Guards the scanout allocation.
pub(crate) const MAX_SCANOUT_DIMENSION: u32 = 7680;

impl VirtioGpu {
    /// Host-driven scanout resize. Updates the reported resolution and raises a
    /// virtio-gpu DISPLAY event + config-change interrupt so the guest WDDM
    /// driver re-queries GET_DISPLAY_INFO/GET_EDID and switches modes. No-op
    /// (returns false) when the size is unchanged or out of range; the caller
    /// delivers the config interrupt via the device wrapper's drain path.
    pub(crate) fn request_display_resolution(&mut self, width: u32, height: u32) -> bool {
        if width == 0
            || height == 0
            || width > MAX_SCANOUT_DIMENSION
            || height > MAX_SCANOUT_DIMENSION
        {
            return false;
        }
        if width == self.requested_width && height == self.requested_height {
            return false;
        }
        // Report the requested mode immediately, but keep presenting the active
        // framebuffer until the guest binds the scanout of its new mode.
        // Clearing or reallocating here exposes a black, partially padded frame
        // while the guest is still rendering the previous mode.
        self.requested_width = width;
        self.requested_height = height;
        self.events_read |= VIRTIO_GPU_EVENT_DISPLAY;
        self.pending_config_change = true;
        self.pci.interrupt_status |= 2;
        true
    }

    pub(crate) fn response_display_info_into(&self, hdr: CtrlHdr, out: &mut Vec<u8>) {
        response_hdr_into(out, VIRTIO_GPU_RESP_OK_DISPLAY_INFO, Some(hdr));
        for scanout in 0..16 {
            if scanout == 0 {
                push_rect(
                    out,
                    Rect {
                        x: 0,
                        y: 0,
                        width: self.requested_width,
                        height: self.requested_height,
                    },
                );
                out.extend_from_slice(&1u32.to_le_bytes());
                out.extend_from_slice(&0u32.to_le_bytes());
            } else {
                out.extend_from_slice(&[0u8; 24]);
            }
        }
    }

    pub(crate) fn response_edid_into(&self, hdr: CtrlHdr, out: &mut Vec<u8>) {
        response_hdr_into(out, VIRTIO_GPU_RESP_OK_EDID, Some(hdr));
        let mut edid = build_edid(self.requested_width, self.requested_height, self.refresh_hz);
        if self.linux_guest {
            give_real_size(&mut edid, self.requested_width, self.requested_height);
        }
        if self.second_display {
            edid[10] = 2; // product BVM0002; the base block's sum stays 0
            edid[127] = edid[127].wrapping_sub(1);
        }
        out.extend_from_slice(&(edid.len() as u32).to_le_bytes());
        out.extend_from_slice(&0u32.to_le_bytes());
        out.extend_from_slice(&edid);
        out.resize(out.len() + (1024 - edid.len()), 0);
    }
}
