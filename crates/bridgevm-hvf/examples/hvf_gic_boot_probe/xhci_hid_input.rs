//! Keyboard and pointer input for the guest's xHCI HID devices: the action
//! grammar input.ctl and the scripts share, and input scripted for a boot.

#[path = "xhci_hid_input/host_wake.rs"]
mod host_wake;
#[path = "xhci_hid_input/key_actions.rs"]
mod key_actions;
#[path = "xhci_hid_input/pointer_actions.rs"]
mod pointer_actions;
#[path = "xhci_hid_input/scripted.rs"]
mod scripted;
#[cfg(test)]
#[path = "xhci_hid_input/scripted_tests.rs"]
mod scripted_tests;
#[cfg(test)]
#[path = "xhci_hid_input/test_support.rs"]
pub mod test_support;

pub(crate) use host_wake::SetupInputHostWake;
pub(crate) use key_actions::parse_setup_input_actions;
pub(crate) use pointer_actions::parse_pointer_input_actions;
pub(crate) use scripted::ScriptedInput;
