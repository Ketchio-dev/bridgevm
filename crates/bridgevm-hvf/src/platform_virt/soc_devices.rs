//! The small on-board devices: UART, RTC, power button, host power page and TPM.

use super::*;
use crate::host_power::HostPower;
use crate::tpm_ppi::{TpmPpi, TpmPpiStats};
use crate::tpm_tis::{TpmTis, TpmTisStats};

impl VirtPlatform {
    pub(crate) fn uart_access(&mut self, offset: u64, op: MmioOp) -> MmioOutcome {
        match op {
            MmioOp::Read { size } => MmioOutcome::ReadValue(self.uart.mmio_read(offset, size)),
            MmioOp::Write { size, value } => {
                self.uart.mmio_write(offset, size, value);
                MmioOutcome::WriteAck
            }
        }
    }

    pub(crate) fn rtc_access(&mut self, offset: u64, op: MmioOp) -> MmioOutcome {
        match op {
            MmioOp::Read { size } => MmioOutcome::ReadValue(self.rtc.mmio_read(offset, size)),
            MmioOp::Write { size, value } => {
                self.rtc.mmio_write(offset, size, value);
                MmioOutcome::WriteAck
            }
        }
    }

    /// Bytes the guest/firmware has written to the UART so far.
    pub fn uart_output(&self) -> &[u8] {
        self.uart.output()
    }

    /// Drain and return everything the guest has written to the UART since the
    /// last drain. Used by the KD serial bridge to forward the guest's
    /// KDCOM/serial-debug transmit stream to a host socket; unlike
    /// `uart_output()` (a non-draining borrow the boot scanner reads) this
    /// consumes the buffer so bytes are forwarded exactly once.
    pub fn take_uart_output(&mut self) -> Vec<u8> {
        self.uart.take_output()
    }

    /// Queue bytes that the guest can read from the PL011 UART data register.
    /// Live probes use this to test firmware/loader input paths while the default
    /// platform remains an unattached, receive-empty serial backend.
    pub fn push_uart_input(&mut self, bytes: &[u8]) {
        self.uart.push_input(bytes);
    }

    /// Number of preloaded PL011 input bytes still waiting to be read.
    pub fn uart_input_len(&self) -> usize {
        self.uart.input_len()
    }

    /// Press the ACPI power button once. Windows reads the GED selector and
    /// applies its power-button action, which needs no guest agent.
    pub fn press_power_button(&mut self) {
        self.acpi_ged
            .press_power_button(&mut self.pending_spi_levels);
    }

    /// Whether a Linux VM sleeps: its last word to the USB controller was to save
    /// it, which Linux does on the way into suspend. Its next start or reset ends
    /// it. The app reads the `BVSLEEP` lines that say so (HvfLinuxGuest.swift).
    pub fn guest_asleep(&self) -> bool {
        self.wake_gpio.is_some() && self.xhci.saved_for_sleep()
    }

    /// Press the wake button once. Linux only wakes: it is not a power button.
    pub fn press_wake_button(&mut self) {
        if let Some(gpio) = self.wake_gpio.as_mut() {
            gpio.press(&mut self.pending_spi_levels);
        }
    }

    pub(crate) fn wake_gpio_access(&mut self, offset: u64, op: MmioOp) -> MmioOutcome {
        let Some(gpio) = self.wake_gpio.as_mut() else {
            return MmioOutcome::Unmapped;
        };
        match op {
            MmioOp::Read { .. } => MmioOutcome::ReadValue(gpio.mmio_read(offset)),
            MmioOp::Write { value, .. } => {
                gpio.mmio_write(offset, value, &mut self.pending_spi_levels);
                MmioOutcome::WriteAck
            }
        }
    }

    pub(crate) fn acpi_ged_access(&mut self, offset: u64, op: MmioOp) -> MmioOutcome {
        match op {
            MmioOp::Read { size } => {
                let events = self
                    .acpi_ged
                    .mmio_read(offset, size, &mut self.pending_spi_levels);
                if events != 0 {
                    println!("BVPOWER guest read events={events:#x}");
                }
                MmioOutcome::ReadValue(events)
            }
            MmioOp::Write { .. } => MmioOutcome::WriteAck,
        }
    }

    /// Show a new reading of the Mac's power source. A change raises the GED
    /// event that makes Windows re-read its AC adapter and battery. Does
    /// nothing when the VM has no battery device.
    pub fn set_host_power(&mut self, power: HostPower) {
        let Some(page) = self.host_power.as_mut() else {
            return;
        };
        let events = page.update(power);
        if events != 0 {
            self.acpi_ged.raise(events, &mut self.pending_spi_levels);
        }
    }

    /// The page is read-only: the guest cannot change what the Mac reports.
    pub(crate) fn host_power_access(&mut self, offset: u64, op: MmioOp) -> MmioOutcome {
        let Some(page) = self.host_power.as_ref() else {
            return MmioOutcome::Unmapped;
        };
        match op {
            MmioOp::Read { size } => MmioOutcome::ReadValue(page.mmio_read(offset, size)),
            MmioOp::Write { .. } => MmioOutcome::WriteAck,
        }
    }

    pub fn tpm_tis_stats(&self) -> Option<TpmTisStats> {
        self.tpm_tis.as_ref().map(TpmTis::stats)
    }

    pub fn tpm_ppi_stats(&self) -> Option<TpmPpiStats> {
        self.tpm_ppi.as_ref().map(TpmPpi::stats)
    }

    pub fn tpm_memory_overwrite_requested(&self) -> bool {
        self.tpm_ppi
            .as_ref()
            .is_some_and(TpmPpi::memory_overwrite_requested)
    }
}
