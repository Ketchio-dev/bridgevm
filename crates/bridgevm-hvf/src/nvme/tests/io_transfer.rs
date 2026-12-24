use super::super::*;
use super::helpers::*;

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
    for (slot, (opcode, lba, last, status)) in [
        (NVM_OP_READ, 7, 0, SC_SUCCESS),
        (NVM_OP_READ, 7, 1, SC_INVALID_FIELD),
        (NVM_OP_WRITE, 7, 1, SC_INVALID_FIELD),
        (NVM_OP_READ, 1 << 40, 0, SC_INVALID_FIELD),
        (NVM_OP_READ, u64::MAX, 0, SC_INVALID_FIELD),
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
