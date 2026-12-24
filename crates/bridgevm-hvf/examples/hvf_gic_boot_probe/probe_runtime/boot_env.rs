//! The scripted UART and xHCI input triggers each boot reads from the environment.

use crate::*;

/// This boot's scripted input, each trigger fired by a prompt or serial marker.
pub(super) struct BootTriggers {
    pub(super) uart: Vec<SerialTriggeredUartInput>,
    pub(super) xhci_hid_boot_key: Vec<XhciHidBootKeyTrigger>,
    pub(super) xhci_setup_input: Vec<XhciSetupInputTrigger>,
    pub(super) xhci_pointer_input: Vec<XhciPointerInputTrigger>,
}

impl BootTriggers {
    /// Reads and reports the triggers in the probe's established order.
    pub(super) fn from_env() -> Self {
        let mut uart = Vec::new();
        uart.extend(SerialTriggeredUartInput::from_env(
            "cd-prompt",
            "BRIDGEVM_UART_RX_ON_CD_PROMPT",
            b"Press any key to boot from CD or DVD",
        ));
        uart.extend(SerialTriggeredUartInput::from_env_with_marker_env(
            "serial-marker",
            "BRIDGEVM_UART_RX_ON_SERIAL_MARKER",
            "BRIDGEVM_UART_RX_SERIAL_MARKER",
        ));
        let mut xhci_hid_boot_key = Vec::new();
        xhci_hid_boot_key.extend(XhciHidBootKeyTrigger::from_env(
            "cd-prompt",
            "BRIDGEVM_XHCI_BOOT_KEY_ON_CD_PROMPT",
        ));
        xhci_hid_boot_key.extend(XhciHidBootKeyTrigger::from_env_with_marker_env(
            "serial-marker",
            "BRIDGEVM_XHCI_BOOT_KEY_ON_SERIAL_MARKER",
            "BRIDGEVM_XHCI_BOOT_KEY_SERIAL_MARKER",
        ));
        let mut xhci_setup_input = Vec::new();
        admit(
            &mut xhci_setup_input,
            XhciSetupInputTrigger::from_env(
                "setup-input",
                "BRIDGEVM_XHCI_SETUP_INPUT_ACTIONS",
                "BRIDGEVM_XHCI_SETUP_INPUT_SERIAL_MARKER",
            ),
            |error| print_setup_input_rejection("setup-input", error),
        );
        admit(
            &mut xhci_setup_input,
            XhciSetupInputTrigger::from_env_with_timing_envs(
                "setup-input-2",
                "BRIDGEVM_XHCI_SETUP_INPUT2_ACTIONS",
                "BRIDGEVM_XHCI_SETUP_INPUT2_SERIAL_MARKER",
                "BRIDGEVM_XHCI_SETUP_INPUT2_FIRE_DELAY_MS",
                "BRIDGEVM_XHCI_SETUP_INPUT2_RAMFB_DELAY_MS",
            ),
            |error| print_setup_input_rejection("setup-input-2", error),
        );
        admit(
            &mut xhci_setup_input,
            XhciSetupInputTrigger::from_env_with_timing_envs(
                "setup-input-3",
                "BRIDGEVM_XHCI_SETUP_INPUT3_ACTIONS",
                "BRIDGEVM_XHCI_SETUP_INPUT3_SERIAL_MARKER",
                "BRIDGEVM_XHCI_SETUP_INPUT3_FIRE_DELAY_MS",
                "BRIDGEVM_XHCI_SETUP_INPUT3_RAMFB_DELAY_MS",
            ),
            |error| print_setup_input_rejection("setup-input-3", error),
        );
        let mut xhci_pointer_input = Vec::new();
        admit(
            &mut xhci_pointer_input,
            XhciPointerInputTrigger::from_env(
                "pointer-input",
                "BRIDGEVM_XHCI_POINTER_INPUT_ACTIONS",
                "BRIDGEVM_XHCI_POINTER_INPUT_SERIAL_MARKER",
            ),
            |error| print_pointer_input_rejection("pointer-input", error),
        );
        Self {
            uart,
            xhci_hid_boot_key,
            xhci_setup_input,
            xhci_pointer_input,
        }
    }

    /// Any trigger at all: the automation pass then runs after every exit.
    pub(super) fn any(&self) -> bool {
        !self.uart.is_empty()
            || !self.xhci_hid_boot_key.is_empty()
            || !self.xhci_setup_input.is_empty()
            || !self.xhci_pointer_input.is_empty()
    }
}

/// A configured trigger joins `triggers`; a rejected one is reported.
fn admit<T, E>(triggers: &mut Vec<T>, configured: Option<Result<T, E>>, reject: impl FnOnce(&E)) {
    match configured {
        Some(Ok(trigger)) => triggers.push(trigger),
        Some(Err(error)) => reject(&error),
        None => {}
    }
}
