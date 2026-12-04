//! Puts the guest's clock back on host time after the Mac sleeps.
//!
//! The guest counter is `mach_absolute_time()` minus the vTimer offset
//! (hv_vcpu.h), and that clock stops while the Mac sleeps, so Windows' wall
//! clock falls behind by every host sleep. Windows reads the RTC only at boot
//! and W32Time syncs about weekly on a workgroup machine. `SystemTime` keeps
//! counting through a sleep and `Instant` (CLOCK_UPTIME_RAW) does not, so a
//! tick whose wall-clock step differs from its monotonic step by more than
//! `RESYNC_GAP` saw a suspension or a Mac clock set forward or back. Once the
//! agent service runs, one `Set-Date` puts the guest on the host's UTC time,
//! read from the host clock when the command is sent. The command is fixed
//! text plus that one integer.
//!
//! The same resync runs once at each boot's first service start. Windows reads
//! the RTC as local time, and the PL031 started at UTC, so in any zone but UTC
//! (new installs take the Mac's) Windows' clock came up off by the zone offset
//! at every boot. Measured live: Korea 9 h behind, Eastern 4 h ahead (daylight
//! time), until a host sleep or W32Time's weekly sync. The PL031 now starts at
//! the Mac's local time (pl031/epoch.rs); this resync still covers a Windows
//! zone that differs from the Mac's and the time before it.

use super::*;
use std::time::{SystemTime, UNIX_EPOCH};

/// Longer than any scheduling stall or clock slew between 250 ms service ticks.
const RESYNC_GAP: Duration = Duration::from_secs(2);

/// From the host's send to the guest PowerShell's start (wire, agent, cmd.exe).
/// The command adds PowerShell's own start-up time itself.
const SEND_LATENCY: Duration = Duration::from_millis(100);

/// .NET ticks (100 ns since 0001-01-01) at the Unix epoch.
const UNIX_EPOCH_TICKS: u64 = 621_355_968_000_000_000;

/// Test only: `GAP_MS@T_MS` makes the detector see one GAP_MS suspension at
/// T_MS on the harness `t=` timeline.
const TEST_SUSPEND_ENV: &str = "BRIDGEVM_TEST_SUSPEND_GAP_MS";

#[derive(Default)]
pub(super) struct HostClock {
    last: Option<(SystemTime, Instant)>,
    /// Suspension or clock step (ms) no sent resync has covered yet; 0 when
    /// none is due.
    pub(super) pending_gap_ms: u64,
    /// The synthetic gap and when it appears.
    pub(super) test_suspend: Option<(Duration, Duration)>,
    /// The synthetic gap once it appeared: as after a real sleep, the wall
    /// clock stays that far ahead.
    test_offset: Duration,
    /// BRIDGEVM_GUEST_RTC_EPOCH: the guest's fixed start time, and the host
    /// time it was taken at.
    pub(super) rtc_epoch: Option<(SystemTime, SystemTime)>,
    /// This boot's service start queued its resync (an agent restart does not
    /// queue another).
    pub(super) boot_resync_queued: bool,
    /// The Mac's time zone, which each resync also sets (time_zone.rs).
    pub(super) zone: super::time_zone::ZoneWatch,
}

impl HostClock {
    pub(super) fn from_env() -> Self {
        Self {
            test_suspend: std::env::var(TEST_SUSPEND_ENV)
                .ok()
                .and_then(|value| parse_test_suspend(&value)),
            rtc_epoch: std::env::var("BRIDGEVM_GUEST_RTC_EPOCH")
                .ok()
                .and_then(|value| value.parse::<u32>().ok().filter(|&seconds| seconds > 0))
                .map(|seconds| {
                    let start = UNIX_EPOCH + Duration::from_secs(seconds.into());
                    (start, SystemTime::now())
                }),
            zone: super::time_zone::ZoneWatch::from_vars(std::env::var("BRIDGEVM_AARCH64_UEFI_VARS").ok().as_deref()),
            ..Self::default()
        }
    }

    /// The time a resync sets: host time, or with BRIDGEVM_GUEST_RTC_EPOCH (a
    /// test image booted at a fixed date) that date plus the wall time since,
    /// so the guest stays on its own timeline.
    pub(super) fn resync_target(&self, now: SystemTime) -> SystemTime {
        match self.rtc_epoch {
            Some((guest_start, host_start)) => {
                guest_start + now.duration_since(host_start).unwrap_or_default()
            }
            None => now,
        }
    }

    /// One tick: the clock pair, plus the test gap once it is due.
    pub(super) fn tick(&mut self, wall: SystemTime, mono: Instant, elapsed: Duration) -> bool {
        if let Some((gap, at)) = self.test_suspend {
            if elapsed >= at && self.last.is_some() {
                self.test_suspend = None;
                self.test_offset = gap;
            }
        }
        self.observe(wall + self.test_offset, mono)
    }

    /// Fold in one tick's clock pair; true when it shows a host suspension
    /// or a host clock step in either direction.
    pub(super) fn observe(&mut self, wall: SystemTime, mono: Instant) -> bool {
        let Some((last_wall, last_mono)) = self.last.replace((wall, mono)) else {
            return false;
        };
        let mono_step = mono.saturating_duration_since(last_mono);
        let gap = match wall.duration_since(last_wall) {
            Ok(step) => step.abs_diff(mono_step),
            Err(back) => back.duration() + mono_step,
        };
        if gap <= RESYNC_GAP {
            return false;
        }
        self.pending_gap_ms = self.pending_gap_ms.saturating_add(gap.as_millis() as u64);
        true
    }
}

pub(super) fn parse_test_suspend(value: &str) -> Option<(Duration, Duration)> {
    let (gap, at) = value.trim().split_once('@')?;
    Some((
        Duration::from_millis(gap.parse().ok()?),
        Duration::from_millis(at.parse().ok()?),
    ))
}

/// Windows' own time setting. `Set-Date` takes local time, so the UTC ticks
/// are converted in the guest, after adding the guest PowerShell's start-up.
/// With `zone`, Windows first takes the Mac's time zone (a Windows ID from
/// the app's table); a failure there is reported and never stops the clock
/// being set. .NET caches the local zone, so the cache is cleared before the
/// conversion.
pub(super) fn time_resync_command(utc_ticks: u64, zone: Option<&str>) -> String {
    let zone = zone.map_or(String::new(), |zone| {
        format!(
            "try{{$z='{zone}';if((Get-TimeZone).Id -ne $z){{Set-TimeZone -Id $z;\
             [TimeZoneInfo]::ClearCachedData();'BVTZ set '+$z}}}}\
             catch{{'BVTZ failed '+$_.Exception.Message}};"
        )
    });
    format!(
        "powershell -NoProfile -NonInteractive -Command \"$ErrorActionPreference='Stop';{zone}\
         $t=[DateTime]::new({utc_ticks},'Utc')+((Get-Date)-[Diagnostics.Process]::GetCurrentProcess().StartTime);\
         $null=Set-Date ($t.ToLocalTime())\""
    )
}

fn is_time_resync(req: &ServiceReq) -> bool {
    matches!(req, ServiceReq::TimeSync)
}

impl AgentConsoleHarness {
    /// Every tick in every state, so a sleep during boot is caught too. Both
    /// clocks are read here, together: the caller's `now` may predate a wait.
    pub(super) fn observe_host_clock(&mut self) {
        // The detector compares two host clocks; the test gap's time is on the
        // harness's own (VM) timeline (boot_clocks).
        let (wall, mono) = (SystemTime::now(), Instant::now());
        let elapsed = bridgevm_hvf::vm_clock::active_now().saturating_duration_since(self.start);
        self.clock.tick(wall, mono, elapsed);
        self.clock.zone.tick(mono);
    }

    /// At most one queued resync. Its time is read when it is sent, so a
    /// queued one already covers a newer gap; one in flight gets a follow-up.
    pub(super) fn enqueue_time_resync(&mut self) {
        let due = self.clock.pending_gap_ms > 0 || self.clock.zone.changed;
        if due && !self.queue.iter().any(is_time_resync) {
            self.queue.push_back(ServiceReq::TimeSync);
        }
    }

    /// A VM pause stopped the guest counter, so Windows' wall clock is behind
    /// by `paused`, as after a host sleep that the tick cannot see.
    pub(crate) fn note_vm_pause(&mut self, paused: std::time::Duration) {
        if paused.is_zero() {
            return;
        }
        let paused_ms = u64::try_from(paused.as_millis()).unwrap_or(u64::MAX);
        self.clock.pending_gap_ms = self.clock.pending_gap_ms.saturating_add(paused_ms);
        self.enqueue_time_resync();
    }

    /// The boot's first service start: put the guest clock on host time once.
    pub(super) fn enqueue_boot_time_resync(&mut self) {
        if !std::mem::replace(&mut self.clock.boot_resync_queued, true) {
            self.requeue_time_resync();
        }
    }

    /// An agent restart may have dropped the resync before it ran.
    pub(super) fn requeue_time_resync(&mut self) {
        if !self.queue.iter().any(is_time_resync) {
            self.queue.push_front(ServiceReq::TimeSync);
        }
    }

    pub(super) fn write_time_resync_line(&mut self, now: Instant) {
        let set = self
            .clock
            .resync_target(SystemTime::now())
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            + SEND_LATENCY;
        println!(
            "BVTIME resync gap_ms={} set_unix_ms={} t={}",
            self.clock.pending_gap_ms,
            set.as_millis(),
            self.t_ms(now)
        );
        self.clock.pending_gap_ms = 0;
        let zone = self.clock.zone.zone_to_set();
        self.clock.zone.changed = false;
        let ticks = UNIX_EPOCH_TICKS + (set.as_nanos() / 100) as u64;
        write_command_wire_line_into(&time_resync_command(ticks, zone), &mut self.service_line_scratch);
    }

    pub(super) fn handle_time_resync_reply(&mut self, line: &str) {
        if let Some((exit_code, output)) = parse_out_line(line) {
            let text = base64_decode(output).unwrap_or_default();
            let text = String::from_utf8_lossy(&text);
            // The zone step's one line (guest text: one bounded line).
            let zone_line = text.lines().find(|line| line.starts_with("BVTZ "));
            if let Some(zone) = zone_line {
                let zone: String = zone.split_whitespace().collect::<Vec<_>>().join(" ");
                println!("{}", zone.chars().take(200).collect::<String>());
            }
            // Windows already in that zone prints nothing: also taken.
            let zone_set = exit_code == 0 && !zone_line.is_some_and(|line| line.starts_with("BVTZ failed"));
            self.clock.zone.resync_answered(zone_set);
            if exit_code != 0 {
                let text: String = text.split_whitespace().collect::<Vec<_>>().join(" ");
                println!(
                    "BVTIME resync failed exit={exit_code} {}",
                    text.chars().take(200).collect::<String>()
                );
            }
            self.complete_in_flight();
        } else if line.starts_with("OUTEND ") {
            self.clock.zone.resync_answered(false);
            self.complete_in_flight();
        }
    }
}

#[cfg(test)]
#[path = "time_resync_tests.rs"]
mod tests;
