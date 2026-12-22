//! A restored controller goes on where the saved one stopped.

use super::*;
use crate::{fwcfg::GuestMemoryMut, msix::MsixMessage, platform_virt::FlatGuestRam, vm_clock};
use std::{
    path::Path,
    sync::{
        atomic::{AtomicUsize, Ordering::SeqCst},
        Arc, Mutex,
    },
    time::{Duration, Instant},
};

const RAM_BASE: u64 = 0x1000_0000;
const BDL: u64 = RAM_BASE + 0x1000;
const PCM: u64 = RAM_BASE + 0x2000;
const CAPTURE_BDL: u64 = RAM_BASE + 0x3000;
const CAPTURE_PCM: u64 = RAM_BASE + 0x4000;
/// 1 ms of 48 kHz stereo s16le, the size of each BDL entry.
const ENTRY: u32 = 192;
const RUN_IOCE: u64 = (SDCTL_RUN | SDCTL_IOCE) as u64;

struct Sink(Arc<Mutex<Vec<u8>>>);

impl HdaPcmSink for Sink {
    fn write_pcm(&mut self, samples: &[u8], _rate: u32, _channels: u8, _bits: u8) {
        self.0.lock().unwrap().extend_from_slice(samples);
    }
}

struct Source(Arc<AtomicUsize>);

impl HdaPcmSource for Source {
    fn read_pcm(&mut self, out: &mut [u8], _rate: u32, _channels: u8, _bits: u8) -> usize {
        out.fill(0x5a);
        out.len()
    }

    fn stream_started(&mut self) {
        self.0.fetch_add(1, SeqCst);
    }
}

fn controller() -> HdaController {
    HdaController::with_pcm_output_path::<&Path>(None)
}

fn descriptor(mem: &mut FlatGuestRam, at: u64, buffer: u64, flags: u32) {
    let mut raw = [0u8; 16];
    raw[..8].copy_from_slice(&buffer.to_le_bytes());
    raw[8..12].copy_from_slice(&ENTRY.to_le_bytes());
    raw[12..].copy_from_slice(&flags.to_le_bytes());
    assert!(mem.write_bytes(at, &raw));
}

/// Every register below the stream descriptors' end, WALCLK included.
fn registers(hda: &HdaController) -> Vec<u64> {
    (0..0xc0)
        .step_by(4)
        .map(|at| hda.mmio_read(at, 4))
        .collect()
}

fn messages(hda: &mut HdaController, enabled: bool) -> Vec<MsixMessage> {
    let mut out = Vec::new();
    hda.drain_pending_msi_into(enabled, 0xfee0_0000, 0x41, &mut out);
    out
}

#[test]
fn running_streams_continue_and_raise_their_next_interrupt() {
    let mut mem = FlatGuestRam::new(RAM_BASE, 0x10000);
    let pcm: Vec<u8> = (0..2 * ENTRY).map(|index| (index % 251) as u8).collect();
    assert!(mem.write_bytes(PCM, &pcm));
    descriptor(&mut mem, BDL, PCM, 0);
    descriptor(&mut mem, BDL + 16, PCM + u64::from(ENTRY), BDL_IOC);
    descriptor(&mut mem, CAPTURE_BDL, CAPTURE_PCM, 0);

    let mut saved = controller();
    for (offset, size, value) in [
        (REG_GCTL, 4, u64::from(GCTL_CRST)),
        (
            REG_INTCTL,
            4,
            u64::from(INTCTL_GIE | INTCTL_PLAYBACK_STREAM),
        ),
        (REG_SD_BDPL, 4, BDL),
        (REG_SD_CBL, 4, u64::from(2 * ENTRY)),
        (REG_SD_LVI, 2, 1),
        (REG_SD_FMT, 2, 0x0011),
        (REG_SD_CTL, 1, RUN_IOCE),
        (REG_CAPTURE_SD_BDPL, 4, CAPTURE_BDL),
        (REG_CAPTURE_SD_CBL, 4, u64::from(ENTRY)),
        (REG_CAPTURE_SD_FMT, 2, 0x0011),
        (REG_CAPTURE_SD_CTL, 1, u64::from(SDCTL_RUN)),
    ] {
        saved.mmio_write(offset, size, value, &mut mem);
    }
    saved.poll_for_duration(&mut mem, Duration::from_micros(500));
    assert_eq!(saved.mmio_read(REG_SD_LPIB, 4), 96);
    std::thread::sleep(Duration::from_millis(2));
    vm_clock::pause();
    let before = registers(&saved);
    let blob = saved.snapshot_state();

    let played = Arc::new(Mutex::new(Vec::new()));
    let starts = Arc::new(AtomicUsize::new(0));
    let mut hda = controller();
    hda.set_pcm_sink(Some(Box::new(Sink(Arc::clone(&played)))));
    hda.set_pcm_source(Some(Box::new(Source(Arc::clone(&starts)))));
    hda.restore_state(&blob);

    assert_ne!(hda.mmio_read(REG_WALLCLK, 4), 0);
    assert_eq!(registers(&hda), before);
    assert!(hda.stream_activity().running());
    assert_eq!(starts.load(SeqCst), 1);
    assert_eq!(messages(&mut hda, true), []);

    // The first poll only takes the time base: the suspended time is not played.
    let start = Instant::now() + Duration::from_secs(3600);
    hda.poll(&mut mem, Some(start));
    assert_eq!(hda.mmio_read(REG_SD_LPIB, 4), 96);
    hda.poll(&mut mem, Some(start + Duration::from_millis(1)));
    assert_eq!(hda.mmio_read(REG_SD_LPIB, 4), 288);
    assert_eq!(messages(&mut hda, true), []);
    assert_eq!(
        mem.read_bytes(CAPTURE_PCM, ENTRY as usize).unwrap(),
        [0x5a; ENTRY as usize]
    );

    // The second entry ends with IOC: one interrupt, and the buffer wraps.
    hda.poll(&mut mem, Some(start + Duration::from_micros(1500)));
    assert_eq!(*played.lock().unwrap(), pcm[96..]);
    assert_eq!(hda.mmio_read(REG_SD_LPIB, 4), 0);
    assert_eq!(
        hda.mmio_read(REG_SD_STS, 1) & u64::from(SDSTS_BCIS),
        u64::from(SDSTS_BCIS)
    );
    assert_eq!(messages(&mut hda, true).len(), 1);

    // The guest acknowledges it, and the next lap interrupts again.
    hda.mmio_write(REG_SD_STS, 1, u64::from(SDSTS_BCIS), &mut mem);
    assert_eq!(messages(&mut hda, true), []);
    hda.poll(&mut mem, Some(start + Duration::from_micros(3500)));
    assert_eq!(messages(&mut hda, true).len(), 1);
    vm_clock::resume();
}

#[test]
fn an_undelivered_message_arrives_once_and_the_codec_keeps_its_settings() {
    let mut mem = FlatGuestRam::new(RAM_BASE, 0x10000);
    let immediate = |hda: &mut HdaController, mem: &mut FlatGuestRam, verb: u64| {
        hda.mmio_write(REG_ICOI, 4, verb, mem);
        hda.mmio_write(REG_ICIS, 2, u64::from(ICIS_ICB), mem);
        hda.mmio_read(REG_ICII, 4)
    };
    let mut saved = controller();
    saved.set_microphone(false);
    for (offset, size, value) in [
        (REG_WAKEEN, 2, 1),
        (REG_INTCTL, 4, u64::from(INTCTL_GIE | INTCTL_CIE)),
        (REG_GCTL, 4, u64::from(GCTL_CRST)),
    ] {
        saved.mmio_write(offset, size, value, &mut mem);
    }
    immediate(&mut saved, &mut mem, 0x0023_a020); // DAC left amp: step 0x20.
    immediate(&mut saved, &mut mem, 0x0027_0650); // DAC stream 5, channel 0.
    assert_eq!(messages(&mut saved, false), []);

    let mut hda = controller();
    hda.restore_state(&saved.snapshot_state());
    assert!(
        !hda.microphone(),
        "the guest keeps the layout it enumerated"
    );
    assert_eq!(hda.mmio_read(REG_GCAP, 2), u64::from(GCAP_64OK_ONE_OUTPUT));
    assert_eq!(immediate(&mut hda, &mut mem, 0x002b_a000), 0x20);
    assert_eq!(immediate(&mut hda, &mut mem, 0x002f_0600), 0x50);
    assert_eq!(messages(&mut hda, true).len(), 1);

    // Delivered but not yet acknowledged: a second restore sends no duplicate.
    let mut again = controller();
    again.restore_state(&hda.snapshot_state());
    assert_ne!(again.mmio_read(REG_INTSTS, 4), 0);
    assert_eq!(messages(&mut again, true), []);
}
