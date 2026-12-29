//! A UVC 1.1 video function on the same high-speed device as the HID interfaces.
//! The camera has one format, one resolution and a bulk endpoint at alternate
//! setting zero. Negotiation always returns that fixed format.

use super::{hid_endpoint::HidEndpoint, usb::SetupPacket, usb_descriptors::*, XhciController};

#[path = "camera_stream.rs"]
mod stream;

pub(super) const CAMERA_DCI: u32 = 9;
const WIDTH: usize = 640;
const HEIGHT: usize = 480;
pub(crate) const FRAME_BYTES: usize = WIDTH * HEIGHT * 2;
const INTERVAL_100NS: u32 = 333_333;
const PAYLOAD: usize = 16_384;
const CLOCK: u32 = 48_000_000;
const BIT_RATE: u32 = (FRAME_BYTES * 8 * 30) as u32;

#[derive(Clone)]
pub(super) struct Camera {
    pub(super) endpoint: HidEndpoint,
    control: u16,
    descriptors: Vec<u8>,
    pub(super) frame_id: bool,
    pub(super) committed: bool,
    frame: Vec<u8>,
    offset: usize,
}

// Controller diagnostics must never include the picture.
impl std::fmt::Debug for Camera {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Camera")
            .field("endpoint", &self.endpoint)
            .field("committed", &self.committed)
            .finish_non_exhaustive()
    }
}

const DEVICE_IAD: [u8; 18] = {
    let mut descriptor = DEVICE_DESCRIPTOR;
    descriptor[4] = 0xef;
    descriptor[5] = 2;
    descriptor[6] = 1;
    descriptor[12] = 1;
    descriptor
};

const PROBE: [u8; 34] = {
    let mut bytes = [0; 34];
    bytes[0] = 1; // fixed interval
    bytes[2] = 1; // format
    bytes[3] = 1; // frame
    let mut i = 0;
    while i < 4 {
        bytes[4 + i] = INTERVAL_100NS.to_le_bytes()[i];
        bytes[18 + i] = (FRAME_BYTES as u32).to_le_bytes()[i];
        bytes[22 + i] = (PAYLOAD as u32).to_le_bytes()[i];
        bytes[26 + i] = CLOCK.to_le_bytes()[i];
        i += 1;
    }
    bytes[30] = 3; // FID and EOF
    bytes
};

impl Camera {
    pub(super) fn new(pad: bool) -> Self {
        let mut d = if pad {
            GAMEPAD_CONFIGURATION.to_vec()
        } else {
            CONFIGURATION_DESCRIPTOR.to_vec()
        };
        let vc = d[4];
        let vs = vc + 1;
        d[4] += 2;
        #[rustfmt::skip]
        d.extend_from_slice(&[
            8, 11, vc, 2, 14, 3, 0, 0, // interface association
            9, 4, vc, 0, 0, 14, 1, 0, 0,
            13, 0x24, 1, 0x10, 1, 52, 0, // class-specific VC header
        ]);
        d.extend_from_slice(&CLOCK.to_le_bytes());
        #[rustfmt::skip]
        d.extend_from_slice(&[
            1, vs,
            18, 0x24, 2, 1, 1, 2, 0, 0, 0, 0, 0, 0, 0, 0, 3, 0, 0, 0, // camera input
            12, 0x24, 5, 2, 1, 0, 0, 2, 0, 0, 0, 0, // processing unit
            9, 0x24, 3, 3, 1, 1, 0, 2, 0, // streaming output
            9, 4, vs, 0, 1, 14, 2, 0, 0,
            14, 0x24, 1, 1, 77, 0, 0x84, 0, 3, 0, 0, 0, 1, 0, // VS input header
            27, 0x24, 4, 1, 1, // uncompressed YUY2 format
            0x59, 0x55, 0x59, 0x32, 0, 0, 0x10, 0, 0x80, 0, 0, 0xaa, 0, 0x38, 0x9b, 0x71,
            16, 1, 0, 0, 0, 0,
            30, 0x24, 5, 1, 0, // frame
        ]);
        d.extend_from_slice(&(WIDTH as u16).to_le_bytes());
        d.extend_from_slice(&(HEIGHT as u16).to_le_bytes());
        d.extend_from_slice(&BIT_RATE.to_le_bytes());
        d.extend_from_slice(&BIT_RATE.to_le_bytes());
        d.extend_from_slice(&(FRAME_BYTES as u32).to_le_bytes());
        d.extend_from_slice(&INTERVAL_100NS.to_le_bytes());
        d.push(1);
        d.extend_from_slice(&INTERVAL_100NS.to_le_bytes());
        d.extend_from_slice(&[6, 0x24, 13, 1, 1, 4]); // BT.601 matrix
        d.extend_from_slice(&[7, 5, 0x84, 2, 0, 2, 0]); // EP4 bulk IN, 512 bytes
        let total = d.len() as u16;
        d[2..4].copy_from_slice(&total.to_le_bytes());
        Self {
            endpoint: HidEndpoint::default(),
            control: vc.into(),
            descriptors: d,
            frame_id: false,
            committed: false,
            frame: Vec::new(),
            offset: 0,
        }
    }

    pub(super) fn data_in(&self, p: SetupPacket) -> Option<&[u8]> {
        if p.bm_request_type == 0x80 && p.request == 6 && p.index == 0 {
            match p.value {
                0x0100 => return Some(&DEVICE_IAD),
                0x0200 => return Some(&self.descriptors),
                _ => {}
            }
        }
        if p.index == self.control || p.index == self.control + 1 {
            match (p.bm_request_type, p.request, p.value) {
                (0x81, 10, 0) => return Some(&[0]), // GET_INTERFACE
                (0x81, 0, 0) => return Some(&[0, 0]),
                (0xa1, 0x81, 0x200) if p.index == self.control => return Some(&[0]), // VC request error
                (0xa1, 0x81, 0x300) if p.index == self.control + 1 => return Some(&[0]), // VS stream error
                _ => {}
            }
        }
        if p.index != self.control + 1
            || p.bm_request_type != 0xa1
            || !matches!(p.value, 0x100 | 0x200)
        {
            return None;
        }
        match p.request {
            0x81 | 0x82 | 0x83 | 0x87 => Some(&PROBE),
            0x84 => Some(&[0; 34]),
            0x85 => Some(&[34, 0]),
            0x86 => Some(&[3]),
            _ => None,
        }
    }

    pub(super) fn acknowledges(&self, p: SetupPacket) -> bool {
        p.length == 0
            && p.value == 0
            && ((p.bm_request_type == 1
                && p.request == 11
                && (p.index == self.control || p.index == self.control + 1))
                || (p.bm_request_type == 2 && p.request == 1 && p.index == 0x84))
    }

    pub(super) fn sets_stream(&self, p: SetupPacket) -> bool {
        p.bm_request_type == 0x21
            && p.request == 1
            && p.index == self.control + 1
            && matches!(p.value, 0x100 | 0x200)
            && matches!(p.length, 26 | 34)
    }

    pub(super) fn reset_delivery(&mut self) {
        self.frame.clear();
        self.offset = 0;
    }
}

impl XhciController {
    pub(crate) fn enable_camera(&mut self) {
        self.camera = Some(Box::new(Camera::new(self.gamepad_enabled())));
    }
    pub(crate) fn camera_enabled(&self) -> bool {
        self.camera.is_some()
    }
}
