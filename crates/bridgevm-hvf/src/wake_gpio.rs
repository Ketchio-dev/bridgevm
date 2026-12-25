//! The wake button of a Linux VM: pin 0 of an ARM PL061 GPIO controller.
//!
//! Linux sleeps by suspend-to-idle here, and then only an interrupt its driver
//! armed for wakeup ends the sleep. Its GED driver arms none (evged.c, up to at
//! least 7.3) and our USB devices offer no remote wakeup, but an ACPI GPIO event
//! declared `ExclusiveAndWake` is armed (gpiolib-acpi.c, gpio-pl061.c). Its
//! `_E00` method is empty: the interrupt alone wakes Linux, so a press can never
//! turn into a power-off.
//!
//! Only what the driver uses is modelled: the interrupt registers of one input
//! pin whose data always reads zero, and the PrimeCell ID.

use crate::machine;

/// Absolute GIC INTID of the controller's interrupt line.
pub const WAKE_GPIO_INTID: u32 = machine::spi_to_intid(machine::SPI_GPIO);

const PIN: u8 = 1 << 0;
const DIR: u64 = 0x400;
const IE: u64 = 0x410;
const RIS: u64 = 0x414;
const MIS: u64 = 0x418;
const IC: u64 = 0x41c;
const ID: u64 = 0xfe0;
/// PL061 peripheral ID, then the PrimeCell ID, a byte per register.
const ID_BYTES: [u8; 8] = [0x61, 0x10, 0x04, 0x00, 0x0d, 0xf0, 0x05, 0xb1];

#[derive(Debug, Default)]
pub struct WakeGpio {
    /// GPIODIR, GPIOIS, GPIOIBE, GPIOIEV and GPIOIE.
    config: [u8; 5],
    pressed: bool,
    line_high: bool,
}

impl WakeGpio {
    /// One press: a rising edge on the pin.
    pub fn press(&mut self, spi_levels: &mut Vec<(u32, bool)>) {
        self.pressed = true;
        self.update_line(spi_levels);
    }

    pub fn mmio_read(&self, offset: u64) -> u64 {
        u64::from(match offset {
            DIR..=IE => self.config[((offset - DIR) / 4) as usize],
            RIS => u8::from(self.pressed),
            MIS => u8::from(self.pressed) & self.config[4],
            ID.. => ID_BYTES[((offset - ID) / 4) as usize % ID_BYTES.len()],
            _ => 0,
        })
    }

    pub fn mmio_write(&mut self, offset: u64, value: u64, spi_levels: &mut Vec<(u32, bool)>) {
        let value = value as u8;
        match offset {
            DIR..=IE => self.config[((offset - DIR) / 4) as usize] = value,
            IC if value & PIN != 0 => self.pressed = false,
            _ => {}
        }
        self.update_line(spi_levels);
    }

    pub fn reset(&mut self, spi_levels: &mut Vec<(u32, bool)>) {
        (self.config, self.pressed) = Default::default();
        self.update_line(spi_levels);
    }

    pub fn snapshot_state(&self) -> Vec<u8> {
        let mut out = crate::checkpoint::StateWriter::new();
        for register in self.config {
            out.write_u8(register);
        }
        out.write_bool(self.pressed);
        out.write_bool(self.line_high);
        out.into_inner()
    }

    pub fn restore_state(&mut self, data: &[u8]) {
        let mut input = crate::checkpoint::StateReader::new(data);
        self.config = std::array::from_fn(|_| input.read_u8());
        self.pressed = input.read_bool();
        self.line_high = input.read_bool();
        input.finish();
    }

    fn update_line(&mut self, spi_levels: &mut Vec<(u32, bool)>) {
        let high = self.pressed && self.config[4] & PIN != 0;
        if std::mem::replace(&mut self.line_high, high) != high {
            spi_levels.push((WAKE_GPIO_INTID, high));
        }
    }
}
