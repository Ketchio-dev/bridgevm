//! A Linux guest's second port, for spice-vdagent: the clipboard.
//!
//! Guest bytes come out as frames, a little-endian u32 length and one guest
//! write. An empty frame is where the guest closed the port, so the reader
//! drops the message the closed agent left unfinished.

use super::*;
use crate::fwcfg::GuestMemoryMut;

/// A guest that asks but does not read loses the answers over this.
const MAX_CLIPBOARD_TO_GUEST: usize = 16 * 1024 * 1024;

impl VirtioConsole {
    pub(crate) fn open_clipboard_port(&mut self) {
        self.ports[CLIPBOARD_PORT_ID as usize].host_open = true;
        self.enqueue_control(PendingControlMessage::port_name(
            CLIPBOARD_PORT_ID,
            SPICE_PORT_NAME,
        ));
        self.enqueue_control(Control::new(CLIPBOARD_PORT_ID, VIRTIO_CONSOLE_PORT_OPEN, 1));
    }

    pub(crate) fn clipboard_write(&mut self, bytes: &[u8]) {
        if !bytes.is_empty() {
            self.clipboard_frame(bytes);
        }
    }

    pub(crate) fn clipboard_port_closed(&mut self) {
        self.clipboard_to_guest.clear();
        // Nor does what the closed agent still said matter.
        self.clipboard_inbound.clear();
        self.clipboard_frame(&[]);
    }

    fn clipboard_frame(&mut self, bytes: &[u8]) {
        let len = bytes.len() as u32;
        self.clipboard_inbound.extend_from_slice(&len.to_le_bytes());
        self.clipboard_inbound.extend_from_slice(bytes);
    }

    /// Whole chunks. Dropped while no agent has the port open, as `agent_send`
    /// does.
    pub fn clipboard_send(&mut self, data: &[u8]) {
        if self.ports[CLIPBOARD_PORT_ID as usize].guest_open
            && self.clipboard_to_guest.len() < MAX_CLIPBOARD_TO_GUEST
        {
            self.clipboard_to_guest.extend(data);
        }
    }

    pub(crate) fn deliver_clipboard_rx(&mut self, mem: &mut dyn GuestMemoryMut) -> bool {
        let mut bytes = std::mem::take(&mut self.clipboard_to_guest);
        let delivered = self.deliver_port_rx(QUEUE_CLIPBOARD_RX, &mut bytes, mem);
        self.clipboard_to_guest = bytes;
        delivered
    }
}
