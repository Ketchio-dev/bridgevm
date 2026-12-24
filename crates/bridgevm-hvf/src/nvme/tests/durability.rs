//! When the guest is told its writes are durable, the host made them so: FLUSH,
//! FUA, the write cache switched off, and shutdown.

use super::super::flush_mode::{self, SyncKind};
use super::super::*;
use super::helpers::*;
use crate::fwcfg::GuestMemoryMut;
use std::{fs, io, path::PathBuf};

const FUA: u32 = 1 << 30;
const SHST_MASK: u64 = 3 << 2;
const SHST_COMPLETE: u64 = 2 << 2;

/// Two writable raw files as NSID 1 and 2, with an I/O queue pair.
struct TwoDisks {
    ctrl: NvmeController,
    mem: FakeMem,
    paths: [PathBuf; 2],
    /// Next admin and I/O slots.
    slots: [u16; 2],
}

impl TwoDisks {
    fn new() -> Self {
        let paths = ["primary", "secondary"].map(temp_path);
        for path in &paths {
            fs::write(path, [0; LBA_SIZE * 8]).unwrap();
        }
        let (mut ctrl, mut mem) = enabled_controller_with_raw_file(&paths[0], true, 0x10000);
        let attached = ctrl.attach_second_namespace_raw_file(&paths[1], true);
        attached.unwrap();
        create_io_queue_pair(&mut ctrl, &mut mem, 0, CREATE_IO_CQ_PC_BIT);
        assert!(mem.write_bytes(DATA_BASE, &[0x73; LBA_SIZE]));
        let slots = [2, 0];
        Self {
            ctrl,
            mem,
            paths,
            slots,
        }
    }

    fn io(&mut self, opcode: u8, nsid: u32, prp1: u64, lba: u32, cdw12: u32) -> u16 {
        let sqe = encode_sqe(opcode, 1, nsid, prp1, lba, 0, cdw12);
        self.slots[1] += 1;
        submit_io(&mut self.ctrl, &mut self.mem, self.slots[1] - 1, &sqe)
    }

    fn flush(&mut self, nsid: u32) -> u16 {
        self.io(NVM_OP_FLUSH, nsid, 0, 0, 0)
    }

    fn write(&mut self, nsid: u32, flags: u32) -> u16 {
        self.io(NVM_OP_WRITE, nsid, DATA_BASE, 0, flags)
    }

    fn set_cache(&mut self, on: bool) -> u16 {
        let feature = u32::from(FEATURE_VOLATILE_WRITE_CACHE);
        let sqe = encode_sqe(ADMIN_OP_SET_FEATURES, 1, 0, 0, feature, on.into(), 0);
        let slot = self.slots[0];
        self.slots[0] += 1;
        submit_admin(&mut self.ctrl, &mut self.mem, slot, &sqe);
        completion_status(&read_completion(&self.mem, ACQ_BASE, slot))
    }

    fn fail_sync(&mut self, nsid: u32, fail: bool) {
        let disk = self.ctrl.backend_for_nsid_mut(nsid).unwrap();
        set_raw_file_sync_failure(disk, fail.then_some(io::ErrorKind::Other));
    }

    /// Sync attempts of each disk.
    fn syncs(&self) -> [usize; 2] {
        [NSID, NSID2].map(|nsid| raw_file_sync_attempts(self.ctrl.backend_for_nsid(nsid).unwrap()))
    }

    /// Write CC with the shutdown notification `shn`; the CSTS after it.
    fn notify(&mut self, shn: u64, enable: u64) -> u64 {
        self.ctrl.mmio_write(REG_CC, 4, shn << 14 | enable);
        self.ctrl.process(&mut self.mem);
        self.ctrl.mmio_read(REG_CSTS, 4)
    }

    fn written(&self) -> [bool; 2] {
        [0, 1].map(|disk| fs::read(&self.paths[disk]).unwrap()[..LBA_SIZE] == [0x73; LBA_SIZE])
    }
}

impl Drop for TwoDisks {
    fn drop(&mut self) {
        for path in &self.paths {
            let _ = fs::remove_file(path);
        }
    }
}

#[test]
fn a_flush_syncs_the_disks_it_names_and_reports_any_failure() {
    let mut disks = TwoDisks::new();
    for (nsid, syncs) in [(NSID, [1, 0]), (NSID2, [1, 1]), (u32::MAX, [2, 2])] {
        assert_eq!(disks.flush(nsid), SC_SUCCESS);
        assert_eq!(disks.syncs(), syncs);
    }
    disks.fail_sync(NSID, true);
    assert_eq!(disks.flush(NSID), SC_INTERNAL_DEVICE_ERROR);
    // Every disk is tried even when an earlier one failed.
    assert_eq!(disks.flush(u32::MAX), SC_INTERNAL_DEVICE_ERROR);
    assert_eq!(disks.syncs(), [4, 3]);
    assert!(disks.ctrl.flush_disk().is_err());
    disks.fail_sync(NSID2, true);
    assert!(disks.ctrl.flush_second_namespace_disk().is_err());
}

#[test]
fn an_inline_flush_or_fua_write_is_a_full_sync() {
    // Without the flush worker (checkpoints, BRIDGEVM_NVME_ASYNC_FLUSH=0)
    // nothing would follow a barrier with the promised F_FULLFSYNC.
    let mut disks = TwoDisks::new();
    assert_eq!(disks.flush(NSID), SC_SUCCESS);
    assert_eq!(disks.write(NSID, FUA), SC_SUCCESS);
    let syncs = flush_mode::recorded_syncs(&disks.paths[0]);
    assert_eq!(syncs, [SyncKind::Full, SyncKind::Full]);
}

#[test]
fn a_read_only_file_has_nothing_to_sync() {
    let source = temp_path("flush-read-only-overlay");
    fs::write(&source, vec![0; LBA_SIZE * 8]).unwrap();
    let (mut ctrl, mut mem) = enabled_controller_with_raw_file(&source, false, 0x10000);
    create_io_queue_pair(&mut ctrl, &mut mem, 0, CREATE_IO_CQ_PC_BIT);
    let flush = encode_sqe(NVM_OP_FLUSH, 1, NSID, 0, 0, 0, 0);
    assert_eq!(submit_io(&mut ctrl, &mut mem, 0, &flush), SC_SUCCESS);
    ctrl.flush_disk().unwrap();
    assert_eq!(raw_file_sync_attempts(&ctrl.disk), 0);
    fs::remove_file(source).ok();
}

#[test]
fn switching_the_write_cache_off_syncs_every_disk_and_reports_failure() {
    let mut disks = TwoDisks::new();
    assert_eq!(disks.set_cache(false), SC_SUCCESS);
    assert_eq!(disks.syncs(), [1, 1]);
    for nsid in [NSID, NSID2] {
        disks.set_cache(true);
        disks.fail_sync(nsid, true);
        assert_eq!(disks.set_cache(false), SC_INTERNAL_DEVICE_ERROR);
        disks.fail_sync(nsid, false);
    }
}

#[test]
fn a_write_syncs_its_disk_before_completion_only_with_fua_or_the_cache_off() {
    for direct in [false, true] {
        for (nsid, others) in [(NSID, [1, 0]), (NSID2, [0, 1])] {
            let mut disks = TwoDisks::new();
            disks.mem.expose_host_ptr = direct;
            assert_eq!(disks.write(nsid, 0), SC_SUCCESS);
            assert_eq!(disks.syncs(), [0, 0]);
            assert_eq!(disks.write(nsid, FUA), SC_SUCCESS);
            assert_eq!(disks.syncs(), others);
            assert_eq!(disks.set_cache(false), SC_SUCCESS);
            // The setting outlives a checkpoint.
            let state = disks.ctrl.snapshot_state();
            disks.ctrl.restore_state(&state);
            let before = disks.syncs();
            assert_eq!(disks.write(nsid, 0), SC_SUCCESS);
            assert_eq!(
                disks.syncs(),
                [before[0] + others[0], before[1] + others[1]]
            );
            disks.fail_sync(nsid, true);
            assert_eq!(disks.write(nsid, 0), SC_INTERNAL_DEVICE_ERROR);
            assert_eq!(disks.written(), others.map(|count| count == 1));
        }
    }
}

#[test]
fn a_write_that_fails_is_not_followed_by_a_sync() {
    for direct in [false, true] {
        let mut disks = TwoDisks::new();
        disks.mem.expose_host_ptr = direct;
        let unbacked = MEM_BASE + 0x10000;
        for (prp1, lba, expected) in [
            (DATA_BASE, 8, SC_LBA_OUT_OF_RANGE | SC_DNR),
            (unbacked, 0, SC_INVALID_FIELD),
        ] {
            let status = disks.io(NVM_OP_WRITE, NSID, prp1, lba, FUA);
            assert_eq!(status, expected);
        }
        // A read-only descriptor makes the host write fail.
        let file = fs::File::open(&disks.paths[0]).unwrap();
        let DiskBackend::RawFile(raw) = &mut disks.ctrl.disk else {
            panic!("raw file required");
        };
        raw.file = file.into();
        assert_eq!(disks.write(NSID, FUA), SC_WRITE_FAULT);
        assert_eq!(disks.syncs(), [0, 0]);
        assert_eq!(disks.written(), [false, false]);
    }
}

#[test]
fn a_shutdown_syncs_every_disk_once_and_a_reset_restarts_the_controller() {
    // Normal and abrupt, and normal with EN cleared in the same write.
    for (shn, enable) in [(1, 1), (2, 1), (1, 0)] {
        let mut disks = TwoDisks::new();
        assert_eq!(disks.notify(0, 1) & SHST_MASK, 0);
        assert_eq!(disks.notify(3, 1) & SHST_MASK, 0, "a reserved value");
        assert_eq!(disks.syncs(), [0, 0]);
        assert_eq!(disks.notify(shn, enable) & SHST_MASK, SHST_COMPLETE);
        assert_eq!(disks.notify(shn, enable) & SHST_MASK, SHST_COMPLETE);
        assert_eq!(disks.notify(0, enable) & SHST_MASK, SHST_COMPLETE);
        assert_eq!(disks.syncs(), [1, 1]);
        if enable == 1 {
            assert_eq!(disks.notify(0, 0), 0);
        }
        assert_eq!(disks.notify(0, 1), 1);
        disks.slots[0] = 0;
        assert_eq!(disks.set_cache(true), SC_SUCCESS);
    }
}

#[test]
fn a_shutdown_whose_sync_failed_never_reports_completion() {
    for nsid in [NSID, NSID2] {
        let mut disks = TwoDisks::new();
        disks.fail_sync(nsid, true);
        let fatal = disks.notify(1, 1);
        assert_eq!(
            fatal & (SHST_MASK | 2),
            1 << 2 | 2,
            "still processing, and fatal"
        );
        assert_eq!(disks.notify(1, 1), fatal);
        assert_eq!(disks.syncs(), [1, 1]);
        disks.fail_sync(nsid, false);
        assert_eq!(disks.notify(0, 0), 0);
        assert_eq!(disks.notify(0, 1), 1);
    }
}

#[test]
fn commands_waiting_at_a_shutdown_never_run() {
    let mut disks = TwoDisks::new();
    // Seven unread completions fill the eight-entry CQ.
    for _ in 0..7 {
        assert_eq!(disks.flush(NSID), SC_SUCCESS);
    }
    let blocked = encode_sqe(NVM_OP_WRITE, 1, NSID, DATA_BASE, 0, 0, 0);
    assert!(disks
        .mem
        .write_bytes(IO_SQ_BASE + 7 * SQ_ENTRY_SIZE, &blocked));
    disks.ctrl.mmio_write(REG_DOORBELL_BASE + 8, 4, 0);
    assert_eq!(disks.notify(2, 1) & SHST_MASK, SHST_COMPLETE);
    let state = disks.ctrl.snapshot_state();
    disks.ctrl.restore_state(&state);
    disks.ctrl.mmio_write(REG_DOORBELL_BASE + 12, 4, 7);
    disks.ctrl.process(&mut disks.mem);
    assert_eq!(disks.written(), [false, false]);
}
