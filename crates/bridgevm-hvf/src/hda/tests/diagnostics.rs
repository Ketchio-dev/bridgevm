//! The `hda poll:` record (diagnostics.rs): the cadence of running polls, kept
//! across controller resets.

use super::super::*;
use super::helpers::{write, RAM_BASE};
use crate::{fwcfg::GuestMemoryMut, platform_virt::FlatGuestRam};
use std::path::Path;
use std::time::{Duration, Instant};

const BDL: u64 = RAM_BASE + 0x1000;
const PCM: u64 = RAM_BASE + 0x4000;
const PERIOD: u32 = 1_920; // 10 ms of 48 kHz stereo s16le.
pub(super) const TWO_PERIODS: [(u32, bool); 2] = [(PERIOD, true), (PERIOD, true)];
const MSI: (u64, u32) = (0x0808_0040, 0x41);
const RUN_WITH_IOC: u64 = (SDCTL_IOCE | SDCTL_RUN) as u64;

/// Program `entries` (bytes, IOC) as the BDL of a 48 kHz stereo s16le stream
/// with stream interrupts enabled, then set RUN. Nothing has polled yet.
pub(super) fn running_stream(entries: &[(u32, bool)]) -> (HdaController, FlatGuestRam) {
    let mut ctrl = HdaController::with_pcm_output_path::<&Path>(None);
    let mut mem = FlatGuestRam::new(RAM_BASE, 0x20000);
    let mut address = PCM;
    for (index, &(length, ioc)) in entries.iter().enumerate() {
        let mut descriptor = [0u8; 16];
        descriptor[..8].copy_from_slice(&address.to_le_bytes());
        descriptor[8..12].copy_from_slice(&length.to_le_bytes());
        descriptor[12..16].copy_from_slice(&u32::from(ioc).to_le_bytes());
        assert!(mem.write_bytes(BDL + 16 * index as u64, &descriptor));
        address += u64::from(length);
    }
    let cbl: u32 = entries.iter().map(|&(length, _)| length).sum();
    write(&mut ctrl, &mut mem, REG_GCTL, 4, 1);
    write(&mut ctrl, &mut mem, REG_SD_BDPL, 4, BDL);
    write(&mut ctrl, &mut mem, REG_SD_CBL, 4, u64::from(cbl));
    write(&mut ctrl, &mut mem, REG_SD_LVI, 2, entries.len() as u64 - 1);
    write(&mut ctrl, &mut mem, REG_SD_FMT, 2, 0x0011);
    let interrupts = u64::from(INTCTL_GIE | INTCTL_PLAYBACK_STREAM);
    write(&mut ctrl, &mut mem, REG_INTCTL, 4, interrupts);
    write(&mut ctrl, &mut mem, REG_SD_CTL, 3, RUN_WITH_IOC);
    (ctrl, mem)
}

/// One host-clocked poll at each offset from `t0`, as vCPU exits drive them.
pub(super) fn poll_at(ctrl: &mut HdaController, mem: &mut FlatGuestRam, t0: Instant, ms: &[u64]) {
    for &offset in ms {
        ctrl.poll(mem, Some(t0 + Duration::from_millis(offset)));
    }
}

#[test]
fn poll_record_buckets_running_gaps_and_counts_the_time_the_cap_drops() {
    let (mut ctrl, mut mem) = running_stream(&TWO_PERIODS);
    // A time-base poll, then gaps of 5, 5 and 250 ms: 5 + 5 + 100 ms play.
    poll_at(&mut ctrl, &mut mem, Instant::now(), &[0, 5, 10, 260]);
    assert_eq!(
        ctrl.polls.record(),
        "hda poll: polls=3 gap_le_10ms=2 gap_le_20ms=0 gap_le_50ms=0 gap_le_100ms=0 \
         gap_gt_100ms=1 max_gap_ms=250 capped_polls=1 capped_lost_ms=150 \
         ioc_completions=11 max_iocs_per_poll=10 msis_sent=0"
    );
}

#[test]
fn poll_gap_buckets_include_their_upper_bound_and_the_cap_starts_above_100_ms() {
    let (mut ctrl, mut mem) = running_stream(&TWO_PERIODS);
    let t0 = Instant::now();
    ctrl.poll(&mut mem, Some(t0));
    let mut at = Duration::ZERO;
    let gaps = [10, 11, 20, 21, 50, 51, 100].map(Duration::from_millis);
    for gap in gaps.into_iter().chain([Duration::from_micros(100_001)]) {
        at += gap;
        ctrl.poll(&mut mem, Some(t0 + at));
    }
    let poll = ctrl.polls.record();
    assert!(
        poll.starts_with(
            "hda poll: polls=8 gap_le_10ms=1 gap_le_20ms=2 gap_le_50ms=2 gap_le_100ms=2 \
             gap_gt_100ms=1 max_gap_ms=100 capped_polls=1 capped_lost_ms=0 "
        ),
        "{poll}"
    );
}

#[test]
fn poll_record_counts_ioc_completions_against_the_msis_sent() {
    let (mut ctrl, mut mem) = running_stream(&TWO_PERIODS);
    let t0 = Instant::now();
    ctrl.poll(&mut mem, Some(t0));
    let mut messages = Vec::new();
    for offset in [5, 10, 260] {
        poll_at(&mut ctrl, &mut mem, t0, &[offset]);
        ctrl.drain_pending_msi_into(true, MSI.0, MSI.1, &mut messages);
        // The guest acknowledges BCIS; the platform drains after every access.
        write(&mut ctrl, &mut mem, REG_SD_STS, 1, u64::from(SDSTS_BCIS));
        ctrl.drain_pending_msi_into(true, MSI.0, MSI.1, &mut messages);
    }
    // The 250 ms poll crosses ten IOCs and sends one MSI.
    assert_eq!(messages.len(), 2);
    let poll = ctrl.polls.record();
    assert!(
        poll.ends_with(" ioc_completions=11 max_iocs_per_poll=10 msis_sent=2"),
        "{poll}"
    );
}

#[test]
fn the_record_covers_guest_and_platform_resets() {
    let (mut ctrl, mut mem) = running_stream(&TWO_PERIODS);
    poll_at(&mut ctrl, &mut mem, Instant::now(), &[0, 10, 30]);
    let before = ctrl.polls.record();
    assert!(before.starts_with("hda poll: polls=2 "), "{before}");
    write(&mut ctrl, &mut mem, REG_GCTL, 4, 0); // guest controller reset
    assert_eq!(ctrl.gctl, 0);
    assert_eq!(ctrl.polls.record(), before);
    ctrl.reset_runtime_state(); // platform reset with the environment's sink
    assert_eq!(ctrl.polls.record(), before);
    ctrl.set_pcm_sink(None); // an installed sink takes the controller-reset path
    ctrl.reset_runtime_state();
    assert_eq!(ctrl.polls.record(), before);
}
