use crate::msix::MsixMessage;

use super::XhciController;

// xHCI 1.22 section 5.4.1: host-system interrupter generation enable.
const USB_CMD_INTE: u32 = 1 << 2;

impl XhciController {
    pub fn drain_pending_msix_into(
        &mut self,
        function_enabled: bool,
        function_masked: bool,
        out: &mut Vec<MsixMessage>,
    ) {
        if self.pending_enabled_interrupter_bits == 0 {
            return;
        }
        let start = out.len();
        self.msix
            .drain_pending_into(function_enabled, function_masked, out);
        // A message deferred while masked also clears IP once it is finally
        // sent (xHCI 4.17.5), matching the auto-clear on the direct raise path.
        for message in &out[start..] {
            self.interrupter_message_sent(usize::from(message.vector));
        }
        self.raise_pending_interrupter_msix_into(function_enabled, function_masked, out);
    }

    /// xHCI routes interrupter `i` to MSI-X vector `i`; raise one message per
    /// interrupter with an enabled pending interrupt.
    ///
    /// Per xHCI 4.17.5, when MSI/MSI-X interrupts are enabled `IMAN.IP` is
    /// cleared automatically as the message is sent. We therefore clear IP on
    /// each interrupter whose message is actually delivered (`msix.raise`
    /// returned `Some`), so a single posted event yields exactly one message
    /// and an un-acknowledged interrupter does not re-fire on every flush. When
    /// delivery is deferred because the vector or function is masked,
    /// `msix.raise` returns `None`, the PBA bit records the pending message, and
    /// we keep IP set so the guest still observes the pending interrupt.
    pub fn raise_pending_interrupter_msix_into(
        &mut self,
        function_enabled: bool,
        function_masked: bool,
        out: &mut Vec<MsixMessage>,
    ) {
        if self.usb_command & USB_CMD_INTE == 0 {
            return;
        }
        let mut pending = self.pending_enabled_interrupter_bits;
        while pending != 0 {
            let vector = pending.trailing_zeros() as u16;
            if let Some(message) = self.msix.raise(vector, function_enabled, function_masked) {
                self.interrupter_message_sent(usize::from(vector));
                out.push(message);
            }
            pending &= !(1u32 << vector);
        }
    }
}
