//! An optional third HID interface on the keyboard and pointer device.
use super::hid_endpoint::{HidEndpoint, DCI7};
use super::XhciController;
use crate::fwcfg::GuestMemoryMut;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct GamepadReport(pub(super) [u8; 15]);

impl GamepadReport {
    /// X, Y and Rx, Ry are the sticks. Z and Rz are the triggers.
    /// The hat starts at north and runs clockwise. Eight means released.
    pub fn new(buttons: u16, hat: u8, axes: [u16; 6]) -> Option<Self> {
        if buttons > 0xfff || hat > 8 || axes.iter().any(|&n| n > 32767) {
            return None;
        }
        let mut bytes = [0; 15];
        for (pair, value) in bytes
            .chunks_exact_mut(2)
            .zip(axes.into_iter().chain([buttons]))
        {
            pair.copy_from_slice(&value.to_le_bytes());
        }
        bytes[14] = hat;
        Some(Self(bytes))
    }
}

#[derive(Debug, Clone)]
pub(super) struct Gamepad {
    pub(super) endpoint: HidEndpoint,
    pub(super) report: GamepadReport,
    pub(super) pending: bool,
}

impl Default for Gamepad {
    fn default() -> Self {
        Self {
            endpoint: HidEndpoint::default(),
            report: GamepadReport::new(0, 8, [16384, 16384, 0, 16384, 16384, 0]).unwrap(),
            pending: true,
        }
    }
}

impl XhciController {
    pub(crate) fn enable_gamepad(&mut self) {
        self.gamepad = Some(Gamepad::default());
    }

    pub(crate) fn gamepad_enabled(&self) -> bool {
        self.gamepad.is_some()
    }

    /// A controller only reports its latest state when polled. In particular,
    /// don't replay old stick positions after the guest stopped polling.
    pub(crate) fn set_gamepad_report(&mut self, report: GamepadReport) {
        if let Some(pad) = &mut self.gamepad {
            pad.pending |= pad.report != report;
            pad.report = report;
        }
    }

    pub(crate) fn drain_gamepad(&mut self, mem: &mut dyn GuestMemoryMut) -> bool {
        self.gamepad.as_ref().is_some_and(|pad| pad.pending)
            && self.process_hid_input(mem, DCI7, false)
    }
}
