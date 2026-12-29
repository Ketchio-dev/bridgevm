//! High-speed bulk-IN. A Windows URB can cross DMA buffers and Link TRBs
//! before the Event Data TRB which identifies its completion.

use super::{Camera, XhciController, CAMERA_DCI, FRAME_BYTES, PAYLOAD};
use crate::{
    fwcfg::GuestMemoryMut,
    xhci::{
        hid_endpoint::{HidEndpoint, EP_STATE_RUNNING},
        trb::*,
    },
};

struct Transfer {
    buffers: Vec<Trb>,
    event: Trb,
    next: u64,
    cycle: bool,
}

impl Transfer {
    fn read(mem: &dyn GuestMemoryMut, endpoint: &HidEndpoint) -> Option<Self> {
        let mut next = endpoint.dequeue;
        let mut cycle = endpoint.dcs;
        let mut buffers = Vec::new();
        // A frame uses many transfers. Bound each descriptor chain independently.
        for _ in 0..64 {
            let trb = read_trb(mem, next).filter(|t| t.has_cycle(cycle))?;
            next = next.checked_add(TRB_SIZE)?;
            match trb_type(trb.control) {
                TRB_TYPE_LINK => {
                    next = trb.link_target();
                    cycle ^= trb.control & TRB_LINK_TOGGLE_CYCLE != 0;
                }
                TRB_TYPE_NORMAL => {
                    buffers.push(trb);
                    if trb.control & TRB_CHAIN == 0 {
                        return Some(Self {
                            buffers,
                            event: trb,
                            next,
                            cycle,
                        });
                    }
                }
                TRB_TYPE_EVENT_DATA if !buffers.is_empty() => {
                    return Some(Self {
                        buffers,
                        event: trb,
                        next,
                        cycle,
                    });
                }
                _ => return None,
            }
        }
        None
    }
}

impl Camera {
    fn frame(&mut self, pixels: &[u8]) {
        self.frame.clear();
        self.offset = 0;
        self.frame_id = !self.frame_id;
        // Each transfer begins with a two-byte UVC header. Only the last has EOF.
        let chunks = pixels.chunks(PAYLOAD - 2);
        let count = chunks.len();
        self.frame.reserve(pixels.len() + count * 2);
        for (index, chunk) in chunks.enumerate() {
            let flags = 0x80 | u8::from(self.frame_id) | (u8::from(index + 1 == count) << 1);
            self.frame.extend_from_slice(&[2, flags]);
            self.frame.extend_from_slice(chunk);
        }
    }
}

impl XhciController {
    pub(crate) fn camera_needs_frame(&self) -> bool {
        self.camera.as_ref().is_some_and(|c| {
            c.committed
                && c.endpoint.pending.is_some()
                && c.endpoint.state == EP_STATE_RUNNING
                && c.frame.is_empty()
        })
    }

    pub(crate) fn camera_frame(&mut self, mem: &mut dyn GuestMemoryMut, pixels: &[u8]) -> bool {
        if !self.camera_needs_frame() || pixels.len() != FRAME_BYTES {
            return false;
        }
        self.camera.as_mut().unwrap().frame(pixels);
        self.process_camera(mem)
    }

    pub(in crate::xhci) fn process_camera(&mut self, mem: &mut dyn GuestMemoryMut) -> bool {
        let mut posted = false;
        for _ in 0..64 {
            let Some(camera) = &mut self.camera else {
                break;
            };
            let ep = &mut camera.endpoint;
            if ep.state != EP_STATE_RUNNING || ep.dequeue == 0 {
                break;
            }
            let Some(td) = Transfer::read(mem, ep) else {
                break;
            };
            let first = td.buffers[0];
            ep.pending = Some((first.gpa, first.status));
            if camera.frame.is_empty() {
                break;
            }
            let remaining = &camera.frame[camera.offset..];
            let payload = &remaining[..remaining.len().min(PAYLOAD - camera.offset % PAYLOAD)];
            let mut room = 0;
            let mut written = 0;
            let mut last = first;
            for buf in td.buffers {
                let len = trb_transfer_length(buf.status) as usize;
                room += len;
                let n = len.min(payload.len() - written);
                if n > 0 {
                    if !mem.write_bytes(buf.parameter, &payload[written..written + n]) {
                        return posted;
                    }
                    last = buf;
                    written += n;
                }
            }
            let short = written < room;
            let code = if short {
                COMPLETION_CODE_SHORT_PACKET
            } else {
                COMPLETION_CODE_SUCCESS
            };
            let mut control = transfer_event_control(1, CAMERA_DCI);
            let (id, len) = if trb_type(td.event.control) == TRB_TYPE_EVENT_DATA {
                control |= TRANSFER_EVENT_ED;
                (td.event.parameter, written)
            } else {
                (last.gpa, room - written)
            };
            if td.event.control & TRB_IOC != 0 || (short && last.control & TRB_ISP != 0) {
                if !self.post_event_to_interrupter(
                    mem,
                    trb_interrupter_target(td.event.status),
                    id,
                    (code << COMPLETION_CODE_SHIFT) | len as u32,
                    control,
                ) {
                    break;
                }
                posted = true;
            }
            let camera = self.camera.as_mut().unwrap();
            camera.offset += written;
            if camera.offset == camera.frame.len() {
                camera.reset_delivery();
            }
            camera.endpoint.dequeue = td.next;
            camera.endpoint.dcs = td.cycle;
            camera.endpoint.pending = None;
            self.write_output_dequeue(mem, CAMERA_DCI);
        }
        posted
    }
}
