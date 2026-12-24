use super::super::*;
use super::helpers::*;
use crate::fwcfg::GuestMemoryMut;

#[test]
fn scattered_transfers_are_byte_identical_direct_and_buffered() {
    for direct in [false, true] {
        let (guest, disk) = scatter_read_gathered(5, direct);
        assert_eq!(guest, disk, "read, direct={direct}");
        let (disk, guest) = scatter_write_result(5, direct);
        assert_eq!(disk, guest, "write, direct={direct}");
    }
}

#[test]
fn the_buffered_path_setting_outlives_a_reset_and_a_disk_change() {
    let mut ctrl = NvmeController::with_disk_image(vec![0x5a; PAGE_SIZE]);
    ctrl.set_direct_dma_enabled(false);
    ctrl.reset_registers_keep_disks();
    assert!(!ctrl.direct_dma_enabled());
    ctrl.load_disk_image(vec![0; PAGE_SIZE]);
    assert!(!ctrl.direct_dma_enabled());
}

#[test]
fn a_transfer_past_the_end_and_an_unknown_command_fail() {
    let (mut ctrl, mut mem) =
        enabled_controller_with_disk_and_mem_len(vec![0; 8 * LBA_SIZE], 0x10000);
    let unknown = encode_sqe(0xfe, 9, 0, DATA_BASE, 0, 0, 0);
    submit_admin(&mut ctrl, &mut mem, 0, &unknown);
    let status = completion_status(&read_completion(&mem, ACQ_BASE, 0));
    assert_eq!(status, SC_INVALID_OPCODE);
    create_io_queue_pair(&mut ctrl, &mut mem, 1, CREATE_IO_CQ_PC_BIT);
    let past_end = SC_LBA_OUT_OF_RANGE | SC_DNR;
    for (slot, (opcode, lba, last, status)) in [
        (NVM_OP_READ, 7, 0, SC_SUCCESS),
        (NVM_OP_READ, 7, 1, past_end),
        (NVM_OP_WRITE, 7, 1, past_end),
        (NVM_OP_READ, 1 << 40, 0, past_end),
        (NVM_OP_READ, u64::MAX, 0, past_end),
    ]
    .into_iter()
    .enumerate()
    {
        let (low, high) = (lba as u32, (lba >> 32) as u32);
        let sqe = encode_sqe(opcode, 1, NSID, DATA_BASE, low, high, last);
        assert_eq!(submit_io(&mut ctrl, &mut mem, slot as u16, &sqe), status);
    }
}

#[test]
fn a_read_merges_the_overlay_wherever_its_chunks_start() {
    let source = temp_path("overlay-merge");
    let mut expected: Vec<u8> = (0..4 * PAGE_SIZE).map(|i| (i % 253) as u8).collect();
    std::fs::write(&source, &expected).unwrap();
    let mut disk = DiskBackend::raw_file(&source, false).unwrap();
    let written = 5 * LBA_SIZE..6 * LBA_SIZE;
    expected[written.clone()].fill(0xf7);
    disk.write_at(written.start as u64, &[0xf7; LBA_SIZE])
        .unwrap();
    // The whole span, and a block whose chunk starts before it.
    for range in [0..3 * PAGE_SIZE, written] {
        let read = disk.read_at(range.start as u64, range.len()).unwrap();
        assert_eq!(read, expected[range]);
    }
    std::fs::remove_file(source).ok();
}

/// The Mac cannot read the image there (here: the file got shorter): the guest
/// sees a failed medium, not a malformed command, on both data paths.
#[test]
fn a_host_read_error_reaches_the_guest_as_an_unrecovered_read() {
    for unlocked in [false, true] {
        let (mut ctrl, mut mem, path) =
            super::unlocked_io::unlocked_controller(&format!("read-error-{unlocked}"));
        ctrl.set_unlocked_io(unlocked);
        std::fs::OpenOptions::new()
            .write(true)
            .open(&path)
            .unwrap()
            .set_len(LBA_SIZE as u64)
            .unwrap();
        let sqe = encode_sqe(NVM_OP_READ, 0x44, NSID, DATA_BASE, 8, 0, 0);
        assert!(mem.write_bytes(IO_SQ_BASE, &sqe));
        ctrl.mmio_write(REG_DOORBELL_BASE + 8, 4, 1);
        ctrl.process(&mut mem);
        // SAFETY: run here, in this FakeMem, while it lives.
        if let Some(io) = unsafe { ctrl.take_io() } {
            io.run(&mem);
        }
        ctrl.process(&mut mem);
        assert_eq!(
            completion_status(&read_completion(&mem, IO_CQ_BASE, 0)),
            SC_UNRECOVERED_READ,
            "unlocked={unlocked}"
        );
        std::fs::remove_file(path).ok();
    }
}
