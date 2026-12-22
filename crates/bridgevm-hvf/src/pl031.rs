//! Minimal PL031 RTC model for the BridgeVM virtual platform.
//!
//! Independently defined from the programmer's model in Arm DDI 0224C, this
//! implements the counter, match interrupt, mask/clear, load, control, and
//! PrimeCell identification registers used by firmware and the guest OS.
//!
//! The counter follows the host's wall clock, as QEMU's default
//! `-rtc clock=host` does. `Instant` (mach_absolute_time) stops while the Mac
//! sleeps, which left the RTC behind by every host sleep.

use std::time::{Duration, SystemTime, UNIX_EPOCH};

mod epoch;
use epoch::host_epoch_seconds;

const RTCDR: u64 = 0x000;
const RTCMR: u64 = 0x004;
const RTCLR: u64 = 0x008;
const RTCCR: u64 = 0x00c;
const RTCIMSC: u64 = 0x010;
const RTCRIS: u64 = 0x014;
const RTCMIS: u64 = 0x018;
const RTCICR: u64 = 0x01c;

const RTCCR_ENABLE: u64 = 1;
const IRQ_MATCH: u32 = 1;

/// A modelled PL031 real-time clock.
#[derive(Debug)]
pub struct Pl031 {
    base_epoch_seconds: u32,
    last_load_value: u32,
    host_start: SystemTime,
    match_value: u32,
    fired_match_value: Option<u32>,
    interrupt_mask: u32,
    raw_interrupt: u32,
}

impl Default for Pl031 {
    fn default() -> Self {
        Self::new()
    }
}

impl Pl031 {
    pub fn new() -> Self {
        Self::new_at_epoch(host_epoch_seconds())
    }

    /// Deterministic constructor for tests.
    pub fn new_at_epoch(epoch_seconds: u32) -> Self {
        Self {
            base_epoch_seconds: epoch_seconds,
            last_load_value: 0,
            host_start: SystemTime::now(),
            match_value: 0,
            fired_match_value: None,
            interrupt_mask: 0,
            raw_interrupt: 0,
        }
    }

    /// MMIO read within the RTC window.
    pub fn mmio_read(&mut self, offset: u64, _size: u8) -> u64 {
        self.refresh_match_interrupt();
        match offset {
            RTCDR => u64::from(self.current_seconds()),
            RTCMR => u64::from(self.match_value),
            RTCLR => u64::from(self.last_load_value),
            RTCCR => RTCCR_ENABLE,
            RTCIMSC => u64::from(self.interrupt_mask),
            RTCRIS => u64::from(self.raw_interrupt),
            RTCMIS => u64::from(self.raw_interrupt & self.interrupt_mask),
            0xfe0 => 0x31,
            0xfe4 => 0x10,
            0xfe8 => 0x14,
            0xfec => 0x00,
            0xff0 => 0x0d,
            0xff4 => 0xf0,
            0xff8 => 0x05,
            0xffc => 0xb1,
            _ => 0,
        }
    }

    /// MMIO write within the RTC window.
    pub fn mmio_write(&mut self, offset: u64, _size: u8, value: u64) {
        match offset {
            RTCMR => {
                self.match_value = value as u32;
                self.fired_match_value = None;
            }
            RTCLR => {
                self.base_epoch_seconds = value as u32;
                self.last_load_value = value as u32;
                self.host_start = SystemTime::now();
                self.fired_match_value = None;
            }
            RTCIMSC => self.interrupt_mask = (value as u32) & IRQ_MATCH,
            RTCICR => self.raw_interrupt &= !((value as u32) & IRQ_MATCH),
            _ => {}
        }
    }

    /// The counter is a base plus the host wall time since `host_start`, and
    /// the wall clock runs on between processes. Saving that start as Unix time
    /// makes the restored counter read the current time, with whatever offset
    /// the guest loaded; an alarm that came due meanwhile fires on the next
    /// access.
    pub fn snapshot_state(&self) -> Vec<u8> {
        let Self {
            base_epoch_seconds,
            last_load_value,
            host_start,
            match_value,
            fired_match_value,
            interrupt_mask,
            raw_interrupt,
        } = self;
        let host_start = host_start.duration_since(UNIX_EPOCH).unwrap_or_default();
        let mut out = crate::checkpoint::StateWriter::new();
        out.write_u32(1);
        out.write_u32(*base_epoch_seconds);
        out.write_u32(*last_load_value);
        out.write_u64(host_start.as_nanos() as u64);
        out.write_u32(*match_value);
        out.write_bool(fired_match_value.is_some());
        out.write_u32(fired_match_value.unwrap_or(0));
        out.write_u32(*interrupt_mask);
        out.write_u32(*raw_interrupt);
        out.into_inner()
    }

    pub fn restore_state(&mut self, data: &[u8]) {
        let mut input = crate::checkpoint::StateReader::new(data);
        assert_eq!(input.read_u32(), 1, "unsupported PL031 snapshot version");
        self.base_epoch_seconds = input.read_u32();
        self.last_load_value = input.read_u32();
        self.host_start = UNIX_EPOCH + Duration::from_nanos(input.read_u64());
        self.match_value = input.read_u32();
        let fired = input.read_bool();
        let fired_match_value = input.read_u32();
        self.fired_match_value = fired.then_some(fired_match_value);
        self.interrupt_mask = input.read_u32();
        self.raw_interrupt = input.read_u32();
        input.finish();
    }

    fn current_seconds(&self) -> u32 {
        // A host clock set back moves the counter back with it.
        let elapsed = match SystemTime::now().duration_since(self.host_start) {
            Ok(ahead) => ahead.as_secs() as u32,
            Err(behind) => (behind.duration().as_secs() as u32).wrapping_neg(),
        };
        self.base_epoch_seconds.wrapping_add(elapsed)
    }

    fn refresh_match_interrupt(&mut self) {
        if self.match_value != 0
            && self.current_seconds() >= self.match_value
            && self.fired_match_value != Some(self.match_value)
        {
            self.raw_interrupt |= IRQ_MATCH;
            self.fired_match_value = Some(self.match_value);
        }
    }
}

#[cfg(test)]
mod tests;

#[cfg(test)]
mod load_register_tests;

#[cfg(test)]
mod snapshot_tests {
    use super::*;

    #[test]
    fn the_restored_clock_kept_running_with_the_guests_offset_and_alarm() {
        const LOADED: u64 = 1_000_000;
        let mut saved = Pl031::new_at_epoch(5);
        saved.mmio_write(RTCLR, 4, LOADED);
        saved.mmio_write(RTCIMSC, 4, 1);
        saved.mmio_write(RTCMR, 4, LOADED + 1);
        let blob = saved.snapshot_state();

        std::thread::sleep(Duration::from_millis(1_100));
        let mut rtc = Pl031::new_at_epoch(77);
        rtc.restore_state(&blob);

        // Suspended time counts: the clock moved on and the alarm came due.
        let now = rtc.mmio_read(RTCDR, 4);
        assert!((LOADED + 1..LOADED + 60).contains(&now), "{now}");
        assert_eq!(rtc.mmio_read(RTCLR, 4), LOADED);
        assert_eq!(rtc.mmio_read(RTCMIS, 4), 1);

        // An acknowledged alarm stays acknowledged across another restore.
        rtc.mmio_write(RTCICR, 4, 1);
        let mut again = Pl031::new_at_epoch(77);
        again.restore_state(&rtc.snapshot_state());
        assert_eq!(again.mmio_read(RTCRIS, 4), 0);
        assert_eq!(again.mmio_read(RTCMR, 4), LOADED + 1);
        assert_eq!(again.mmio_read(RTCIMSC, 4), 1);
    }
}
