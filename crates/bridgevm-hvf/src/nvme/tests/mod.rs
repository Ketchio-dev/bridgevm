use super::*;
use crate::fwcfg::GuestMemoryMut;
use crate::msix::MsixMessage;
use crate::pcie::NVME_MSIX_PBA_OFFSET;
use crate::pcie::NVME_MSIX_TABLE_OFFSET;
use helpers::*;
use std::fs;

mod admin_commands;
mod async_flush;
mod completion_order;
mod dataset_management;
mod disc;
mod disk;
mod disk_full;
mod durability;
mod export_stream;
mod helpers;
mod io_transfer;
mod prp;
mod queues;
mod restore_prp;
mod scratch_path;
mod unlocked_dsm;
mod unlocked_io;
#[cfg(target_os = "macos")]
#[test]
fn cap_advertises_configured_mqes_and_zero_dstrd() {
    let ctrl = NvmeController::new(0);
    let cap = ctrl.mmio_read(REG_CAP, 8);
    // MQES is 0-based; we advertise MAX_QUEUE_ENTRIES.
    let mqes = (cap & 0xffff) as u16 + 1;
    assert_eq!(mqes, MAX_QUEUE_ENTRIES);
    // DSTRD (bits 35:32) must be 0 ⇒ 4-byte doorbell stride.
    assert_eq!((cap >> 32) & 0xf, 0);
    // NVM command set bit (37) must be set.
    assert_ne!(cap & (1 << 37), 0);
}

#[test]
fn msix_table_and_pba_live_in_bar0_without_overlapping_doorbells() {
    let mut ctrl = NvmeController::new(0);
    let table = u64::from(NVME_MSIX_TABLE_OFFSET);
    let pba = u64::from(NVME_MSIX_PBA_OFFSET);

    assert_eq!(ctrl.mmio_read(table + 12, 4), 1, "vectors start masked");
    ctrl.mmio_write(table, 8, 0x0808_0000);
    ctrl.mmio_write(table + 8, 4, 35);

    assert_eq!(ctrl.raise_msix(0, true, false), None);
    assert_eq!(ctrl.mmio_read(pba, 8), 1, "masked vector sets PBA bit");

    ctrl.mmio_write(table + 12, 4, 0);
    assert_eq!(
        ctrl.drain_pending_msix(true, false),
        vec![MsixMessage {
            vector: 0,
            address: 0x0808_0000,
            data: 35,
        }]
    );
    assert_eq!(ctrl.mmio_read(pba, 8), 0);
}

#[test]
fn vs_reads_1_4_0() {
    let ctrl = NvmeController::new(0);
    assert_eq!(ctrl.mmio_read(REG_VS, 4), u64::from(NVME_VERSION_1_4_0));
    assert_eq!(ctrl.mmio_read(REG_VS, 4), 0x0001_0400);
}

#[test]
fn disk_image_constructor_pads_and_snapshots_media() {
    let mut ctrl = NvmeController::with_disk_image(vec![0xaa; LBA_SIZE + 7]);
    assert_eq!(ctrl.disk_image().len(), LBA_SIZE * 2);
    assert_eq!(ctrl.block_count(), 2);
    assert_eq!(ctrl.disk_image()[0], 0xaa);
    assert_eq!(ctrl.disk_image()[LBA_SIZE + 6], 0xaa);
    assert_eq!(ctrl.disk_image()[LBA_SIZE + 7], 0);

    ctrl.load_disk_image(vec![0xbb; 3]);
    assert_eq!(ctrl.disk_image().len(), LBA_SIZE);
    assert_eq!(ctrl.block_count(), 1);
    assert_eq!(&ctrl.disk_image()[..3], &[0xbb; 3]);
}

/// The primary disk and NSID 2, each over a read-only and a writable file.
#[test]
fn guest_writes_reach_a_writable_file_and_otherwise_stay_in_this_run() {
    for (nsid, write_back) in [(NSID, false), (NSID, true), (NSID2, false), (NSID2, true)] {
        let source = temp_path("raw-namespace");
        let original = vec![0x21; LBA_SIZE * 16];
        fs::write(&source, &original).unwrap();
        let (mut ctrl, mut mem) = if nsid == NSID {
            enabled_controller_with_raw_file(&source, write_back, 0x10000)
        } else {
            let (mut ctrl, mem) = enabled_controller();
            let attached = ctrl.attach_second_namespace_raw_file(&source, write_back);
            attached.unwrap();
            (ctrl, mem)
        };
        create_io_queue_pair(&mut ctrl, &mut mem, 0, CREATE_IO_CQ_PC_BIT);
        assert!(mem.write_bytes(DATA_BASE, &[0x84; LBA_SIZE]));
        let write = encode_sqe(NVM_OP_WRITE, 1, nsid, DATA_BASE, 5, 0, 0);
        assert_eq!(submit_io(&mut ctrl, &mut mem, 0, &write), SC_SUCCESS);
        let read = encode_sqe(NVM_OP_READ, 2, nsid, DATA_BASE + 0x1000, 5, 0, 0);
        assert_eq!(submit_io(&mut ctrl, &mut mem, 1, &read), SC_SUCCESS);
        let back = mem.read_bytes(DATA_BASE + 0x1000, LBA_SIZE).unwrap();
        assert_eq!(back, [0x84; LBA_SIZE]);

        let mut written = original.clone();
        written[5 * LBA_SIZE..6 * LBA_SIZE].fill(0x84);
        let mut exported = Vec::new();
        if nsid == NSID {
            ctrl.export_disk_into(&mut exported).unwrap();
        } else {
            ctrl.export_second_namespace_into(&mut exported).unwrap();
        }
        assert_eq!(exported, written);
        // A writable file has the bytes at completion, before any flush.
        let expected = if write_back { written } else { original };
        assert_eq!(fs::read(&source).unwrap(), expected);
        fs::remove_file(source).ok();
    }
}

#[test]
fn enabling_cc_sets_csts_rdy() {
    let mut ctrl = NvmeController::new(0);
    assert_eq!(
        ctrl.mmio_read(REG_CSTS, 4) & 1,
        0,
        "RDY clear before enable"
    );
    ctrl.mmio_write(
        REG_AQA,
        4,
        (u32::from(QDEPTH - 1) << 16 | u32::from(QDEPTH - 1)).into(),
    );
    ctrl.mmio_write(REG_ASQ, 8, ASQ_BASE);
    ctrl.mmio_write(REG_ACQ, 8, ACQ_BASE);
    ctrl.mmio_write(REG_CC, 4, u64::from(CC_EN_BIT));
    assert_eq!(ctrl.mmio_read(REG_CSTS, 4) & 1, 1, "RDY follows CC.EN");
    // Disabling clears RDY again.
    ctrl.mmio_write(REG_CC, 4, 0);
    assert_eq!(ctrl.mmio_read(REG_CSTS, 4) & 1, 0);
}

#[test]
fn process_reports_admin_completion_vector_zero() {
    let (mut ctrl, mut mem) = enabled_controller();
    let sqe = encode_sqe(
        ADMIN_OP_IDENTIFY,
        0x56,
        0,
        DATA_BASE,
        IDENTIFY_CNS_CONTROLLER,
        0,
        0,
    );
    assert!(mem.write_bytes(ASQ_BASE, &sqe));
    ctrl.mmio_write(REG_DOORBELL_BASE, 4, 1);

    assert_eq!(
        ctrl.process(&mut mem),
        vec![NvmeCompletionEvent { cqid: 0, vector: 0 }]
    );
    let trace = ctrl.recent_command_trace();
    assert_eq!(trace.len(), 1);
    assert_eq!(trace[0].sqid, 0);
    assert_eq!(trace[0].cqid, 0);
    assert_eq!(trace[0].sq_head, 0);
    assert_eq!(trace[0].sq_tail, 1);
    assert_eq!(trace[0].sq_entry_gpa, ASQ_BASE);
    assert_eq!(trace[0].opcode, ADMIN_OP_IDENTIFY);
    assert_eq!(trace[0].command_id, 0x56);
    assert_eq!(trace[0].prp1, DATA_BASE);
    assert_eq!(trace[0].cdw10, IDENTIFY_CNS_CONTROLLER);
    assert_eq!(trace[0].status, SC_SUCCESS);
    assert!(trace[0].completion_posted);
    assert_eq!(
        trace[0].completion,
        Some(NvmeCompletionTrace { cqid: 0, vector: 0 })
    );
}

#[test]
fn async_event_request_is_accepted_and_left_pending() {
    let (mut ctrl, mut mem) = enabled_controller();
    let sqe = encode_sqe(ADMIN_OP_ASYNC_EVENT_REQUEST, 0x77, 0, 0, 0, 0, 0);
    assert!(mem.write_bytes(ASQ_BASE, &sqe));
    ctrl.mmio_write(REG_DOORBELL_BASE, 4, 1);

    assert_eq!(ctrl.process(&mut mem), Vec::<NvmeCompletionEvent>::new());
    let admin_sq = ctrl.sqs[0].as_ref().expect("admin SQ installed");
    assert_eq!(admin_sq.head, 1, "AER consumes an SQ entry");
    assert_eq!(read_completion(&mem, ACQ_BASE, 0), [0u8; 16]);
    assert_eq!(ctrl.async_event_requests.len(), 1);

    let trace = ctrl.recent_command_trace();
    assert_eq!(trace.len(), 1);
    assert_eq!(trace[0].opcode, ADMIN_OP_ASYNC_EVENT_REQUEST);
    assert_eq!(trace[0].command_id, 0x77);
    assert_eq!(trace[0].status, SC_SUCCESS);
    assert!(!trace[0].completion_posted);
    assert_eq!(trace[0].completion, None);
}

#[test]
fn nvme_reset_preserving_media_clears_controller_state() {
    // Given: both namespaces carry guest-written data and volatile controller
    // state is dirty.
    let (mut ctrl, mut mem) = enabled_controller();
    ctrl.attach_second_namespace(LBA_SIZE * 8);
    create_io_queue_pair(&mut ctrl, &mut mem, 0, CREATE_IO_CQ_PC_BIT);

    let ns1_pattern: Vec<u8> = (0..LBA_SIZE).map(|i| 0x40 | (i % 0x20) as u8).collect();
    assert!(mem.write_bytes(DATA_BASE, &ns1_pattern));
    let ns1_write = encode_sqe(NVM_OP_WRITE, 0x41, NSID, DATA_BASE, 3, 0, 0);
    assert!(mem.write_bytes(IO_SQ_BASE, &ns1_write));
    ctrl.mmio_write(REG_DOORBELL_BASE + 2 * 4, 4, 1);
    ctrl.process(&mut mem);
    assert_eq!(
        completion_status(&read_completion(&mem, IO_CQ_BASE, 0)),
        SC_SUCCESS
    );

    let ns2_pattern: Vec<u8> = (0..LBA_SIZE).map(|i| 0x80 | (i % 0x40) as u8).collect();
    ctrl.backend_for_nsid_mut(NSID2)
        .expect("NSID 2 attached")
        .write_at(0, &ns2_pattern)
        .unwrap();

    let aer = encode_sqe(ADMIN_OP_ASYNC_EVENT_REQUEST, 0x42, 0, 0, 0, 0, 0);
    assert!(mem.write_bytes(ASQ_BASE + 2 * SQ_ENTRY_SIZE, &aer));
    ctrl.mmio_write(REG_DOORBELL_BASE, 4, 3);
    ctrl.process(&mut mem);
    assert_eq!(ctrl.async_event_requests.len(), 1);
    ctrl.mmio_write(NVME_MSIX_TABLE_OFFSET.into(), 8, 0x0808_0000);
    ctrl.mmio_write(u64::from(NVME_MSIX_TABLE_OFFSET) + 8, 4, 35);
    assert_eq!(ctrl.raise_msix(0, true, false), None);
    assert!(!ctrl.recent_command_trace().is_empty());

    // When: the platform reboot path resets controller registers without
    // replacing namespace backing stores.
    ctrl.reset_registers_keep_disks();

    // Then: namespace contents survive but controller-visible volatile state
    // returns to power-on defaults.
    let ns1_start = 3 * LBA_SIZE;
    assert_eq!(
        &ctrl.disk_image()[ns1_start..ns1_start + LBA_SIZE],
        ns1_pattern.as_slice()
    );
    assert_eq!(
        ctrl.backend_for_nsid_mut(NSID2)
            .expect("NSID 2 attached")
            .read_at(0, LBA_SIZE)
            .unwrap(),
        ns2_pattern
    );
    assert_eq!(ctrl.mmio_read(REG_CC, 4), 0);
    assert_eq!(ctrl.mmio_read(REG_CSTS, 4) & u64::from(CSTS_RDY_BIT), 0);
    assert_eq!(ctrl.mmio_read(REG_AQA, 4), 0);
    assert_eq!(ctrl.mmio_read(REG_ASQ, 8), 0);
    assert_eq!(ctrl.mmio_read(REG_ACQ, 8), 0);
    assert_eq!(ctrl.sqs.len(), 1);
    assert!(ctrl.sqs[0].is_none());
    assert_eq!(ctrl.cqs.len(), 1);
    assert!(ctrl.cqs[0].is_none());
    assert_eq!(ctrl.async_event_requests.len(), 0);
    assert!(ctrl.recent_command_trace().is_empty());
    assert_eq!(
        ctrl.drain_pending_msix(true, false),
        Vec::<MsixMessage>::new()
    );
    assert!(ctrl.volatile_write_cache_enabled);
}
