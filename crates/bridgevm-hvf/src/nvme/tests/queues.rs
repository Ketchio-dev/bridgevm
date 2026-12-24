//! Queue creation, deletion, doorbells and completion-ring backpressure.

use super::super::*;
use super::helpers::*;
use crate::fwcfg::GuestMemoryMut;

const INVALID_QUEUE_IDENTIFIER: u16 = 0x0101;
const INVALID_QUEUE_SIZE: u16 = 0x0102;
const INVALID_QUEUE_DELETION: u16 = 0x010c;

const SQ2_BASE: u64 = MEM_BASE + 0x20000;
const CQ2_BASE: u64 = MEM_BASE + 0x21000;

struct Rig {
    ctrl: NvmeController,
    mem: FakeMem,
}

impl Rig {
    fn new() -> Self {
        let (ctrl, mem) = enabled_controller_with_mem_len(0x40000);
        Self { ctrl, mem }
    }

    /// QID 1 with an `cq_entries`-entry CQ and an 8-entry SQ.
    fn with_pair(cq_entries: u16) -> Self {
        let mut rig = Self::new();
        assert_eq!(rig.create_cq(1, IO_CQ_BASE, cq_entries), SC_SUCCESS);
        assert_eq!(rig.create_sq(1, IO_SQ_BASE, QDEPTH, 1), SC_SUCCESS);
        rig
    }

    fn doorbell(&mut self, index: u64, value: u16) {
        let at = REG_DOORBELL_BASE + index * 4;
        self.ctrl.mmio_write(at, 4, value.into());
        self.ctrl.process(&mut self.mem);
    }

    fn admin(&mut self, opcode: u8, prp1: u64, cdw10: u32, cdw11: u32) -> u16 {
        let sq = self.ctrl.sqs[0].as_ref().unwrap().head;
        let cq = self.ctrl.cqs[0].as_ref().unwrap().tail;
        let sqe = encode_sqe(opcode, 1, 0, prp1, cdw10, cdw11, 0);
        assert!(self
            .mem
            .write_bytes(ASQ_BASE + u64::from(sq) * SQ_ENTRY_SIZE, &sqe));
        self.doorbell(0, (sq + 1) % QDEPTH);
        self.doorbell(1, (cq + 1) % QDEPTH);
        completion_status(&read_completion(&self.mem, ACQ_BASE, cq))
    }

    fn create_cq(&mut self, qid: u16, base: u64, entries: u16) -> u16 {
        let size = u32::from(entries.wrapping_sub(1)) << 16;
        self.admin(ADMIN_OP_CREATE_IO_CQ, base, size | u32::from(qid), 1)
    }

    fn create_sq(&mut self, qid: u16, base: u64, entries: u16, cqid: u16) -> u16 {
        let size = u32::from(entries.wrapping_sub(1)) << 16;
        let cqid = u32::from(cqid) << 16;
        self.admin(ADMIN_OP_CREATE_IO_SQ, base, size | u32::from(qid), cqid | 1)
    }

    fn delete(&mut self, opcode: u8, qid: u16) -> u16 {
        self.admin(opcode, 0, qid.into(), 0)
    }

    /// Put a write of `byte` to block `lba` in `slot`; `byte` is also its ID.
    fn stage(&mut self, sq: u64, slot: u16, lba: u32, byte: u8) {
        let data = DATA_BASE + u64::from(byte) * LBA_SIZE as u64;
        assert!(self.mem.write_bytes(data, &[byte; LBA_SIZE]));
        let write = encode_sqe(NVM_OP_WRITE, byte.into(), NSID, data, lba, 0, 0);
        assert!(self
            .mem
            .write_bytes(sq + u64::from(slot) * SQ_ENTRY_SIZE, &write));
    }

    /// The first byte of each of the first `N` blocks.
    fn blocks<const N: usize>(&self) -> [u8; N] {
        std::array::from_fn(|lba| self.ctrl.disk_image()[lba * LBA_SIZE])
    }

    /// Command ID and phase of a successful completion.
    fn completion(&self, cq: u64, slot: u16) -> (u8, u8) {
        let entry = read_completion(&self.mem, cq, slot);
        assert_eq!(completion_status(&entry), SC_SUCCESS);
        (entry[12], entry[14] & 1)
    }
}

/// Two writes on a two-entry CQ: the second waits for the first's completion
/// to be consumed.
fn blocked_write() -> Rig {
    let mut rig = Rig::with_pair(2);
    rig.stage(IO_SQ_BASE, 0, 0, 11);
    rig.stage(IO_SQ_BASE, 1, 1, 12);
    rig.doorbell(2, 2);
    assert_eq!(rig.blocks(), [11, 0]);
    rig
}

#[test]
fn a_full_cq_defers_writes_until_the_guest_consumes_and_then_wraps() {
    let mut rig = Rig::with_pair(3);
    // A second SQ shares the CQ; a third has its own.
    assert_eq!(rig.create_sq(2, SQ2_BASE, QDEPTH, 1), SC_SUCCESS);
    assert_eq!(rig.create_cq(3, CQ2_BASE, 2), SC_SUCCESS);
    assert_eq!(rig.create_sq(3, SQ2_BASE + 0x2000, QDEPTH, 3), SC_SUCCESS);
    rig.stage(IO_SQ_BASE, 0, 0, 11);
    rig.stage(IO_SQ_BASE, 1, 1, 12);
    rig.stage(IO_SQ_BASE, 2, 2, 13);
    rig.stage(SQ2_BASE, 0, 3, 14);
    rig.stage(SQ2_BASE + 0x2000, 0, 4, 15);
    rig.doorbell(2, 3);
    rig.doorbell(4, 1);
    rig.doorbell(6, 1);
    assert_eq!(rig.blocks(), [11, 12, 0, 0, 15]);
    assert_eq!(rig.completion(IO_CQ_BASE, 0), (11, 1));
    assert_eq!(rig.completion(IO_CQ_BASE, 1), (12, 1));
    assert_eq!(rig.completion(CQ2_BASE, 0), (15, 1));
    rig.doorbell(3, 1);
    assert_eq!(rig.blocks(), [11, 12, 13, 0, 15]);
    assert_eq!(rig.completion(IO_CQ_BASE, 2), (13, 1));
    rig.doorbell(3, 2);
    assert_eq!(rig.blocks(), [11, 12, 13, 14, 15]);
    assert_eq!(
        rig.completion(IO_CQ_BASE, 0),
        (14, 0),
        "the phase flips on wrap"
    );
}

#[test]
fn a_bad_create_reserves_nothing_and_leaves_a_live_queue_alone() {
    let mut rig = Rig::new();
    let past = MAX_IO_QUEUE_PAIRS + 1;
    let long = MAX_QUEUE_ENTRIES + 1;
    assert_eq!(rig.create_cq(0, IO_CQ_BASE, 8), SC_INVALID_FIELD);
    assert_eq!(rig.create_cq(past, IO_CQ_BASE, 8), SC_INVALID_FIELD);
    assert_eq!(rig.create_cq(1, IO_CQ_BASE, 1), INVALID_QUEUE_SIZE);
    assert_eq!(rig.create_cq(1, IO_CQ_BASE, long), INVALID_QUEUE_SIZE);
    let scattered = rig.admin(ADMIN_OP_CREATE_IO_CQ, IO_CQ_BASE, 7 << 16 | 1, 0);
    assert_eq!(scattered, SC_INVALID_FIELD);
    assert_eq!(
        rig.create_sq(1, IO_SQ_BASE, 8, 1),
        SC_INVALID_FIELD,
        "no CQ yet"
    );
    assert_eq!(rig.create_cq(1, IO_CQ_BASE, MAX_QUEUE_ENTRIES), SC_SUCCESS);
    assert_eq!(rig.create_sq(past, IO_SQ_BASE, 8, 1), SC_INVALID_FIELD);
    assert_eq!(rig.create_sq(1, IO_SQ_BASE, 1, 1), INVALID_QUEUE_SIZE);
    assert_eq!(rig.create_sq(1, IO_SQ_BASE, long, 1), INVALID_QUEUE_SIZE);
    assert_eq!(rig.create_sq(1, IO_SQ_BASE, 8, 0), INVALID_QUEUE_IDENTIFIER);
    assert_eq!(
        rig.create_sq(1, IO_SQ_BASE, MAX_QUEUE_ENTRIES, 1),
        SC_SUCCESS
    );

    let mut rig = blocked_write();
    assert_eq!(rig.create_cq(1, CQ2_BASE, 2), INVALID_QUEUE_IDENTIFIER);
    assert_eq!(rig.create_sq(1, SQ2_BASE, 8, 1), INVALID_QUEUE_IDENTIFIER);
    assert_eq!(rig.blocks(), [11, 0]);
    rig.doorbell(3, 1);
    assert_eq!(rig.blocks(), [11, 12]);
    assert_eq!(rig.completion(IO_CQ_BASE, 1), (12, 1));
}

#[test]
fn a_cq_interrupts_on_any_vector_the_device_has() {
    for (vector, status) in [
        (1, SC_SUCCESS),
        (crate::pcie::NVME_MSIX_VECTOR_COUNT - 1, SC_SUCCESS),
        (crate::pcie::NVME_MSIX_VECTOR_COUNT, SC_INVALID_FIELD),
    ] {
        let mut rig = Rig::new();
        let flags = u32::from(vector) << CREATE_IO_CQ_IV_SHIFT | CREATE_IO_CQ_IEN_BIT | 1;
        let created = rig.admin(ADMIN_OP_CREATE_IO_CQ, IO_CQ_BASE, 7 << 16 | 1, flags);
        assert_eq!(created, status);
        if status == SC_SUCCESS {
            assert_eq!(rig.create_sq(1, IO_SQ_BASE, 8, 1), SC_SUCCESS);
            rig.stage(IO_SQ_BASE, 0, 0, 11);
            rig.ctrl.mmio_write(REG_DOORBELL_BASE + 8, 4, 1);
            let events = rig.ctrl.process(&mut rig.mem);
            assert_eq!(events, [NvmeCompletionEvent { cqid: 1, vector }]);
        }
    }
}

#[test]
fn deleting_an_sq_or_resetting_drops_its_unfetched_commands() {
    for reset in [false, true] {
        let mut rig = blocked_write();
        if reset {
            rig.ctrl.mmio_write(REG_CC, 4, 0);
            rig.ctrl.mmio_write(REG_CC, 4, 1);
        } else {
            assert_eq!(rig.delete(ADMIN_OP_DELETE_IO_SQ, 1), SC_SUCCESS);
        }
        rig.doorbell(3, 1);
        assert_eq!(rig.blocks(), [11, 0]);
        assert_eq!(read_completion(&rig.mem, IO_CQ_BASE, 1), [0; 16]);
    }
}

#[test]
fn queues_delete_in_order_and_come_back_at_new_addresses_without_old_work() {
    let mut rig = blocked_write();
    for opcode in [ADMIN_OP_DELETE_IO_SQ, ADMIN_OP_DELETE_IO_CQ] {
        for qid in [0, 2, MAX_IO_QUEUE_PAIRS + 1, u16::MAX] {
            assert_eq!(rig.delete(opcode, qid), INVALID_QUEUE_IDENTIFIER);
        }
    }
    let in_use = rig.delete(ADMIN_OP_DELETE_IO_CQ, 1);
    assert_eq!(in_use, INVALID_QUEUE_DELETION);
    for opcode in [ADMIN_OP_DELETE_IO_SQ, ADMIN_OP_DELETE_IO_CQ] {
        assert_eq!(rig.delete(opcode, 1), SC_SUCCESS);
        assert_eq!(rig.delete(opcode, 1), INVALID_QUEUE_IDENTIFIER);
    }
    assert_eq!(rig.create_cq(1, CQ2_BASE, 2), SC_SUCCESS);
    assert_eq!(rig.create_sq(1, SQ2_BASE, 2, 1), SC_SUCCESS);
    rig.stage(SQ2_BASE, 0, 2, 13);
    rig.doorbell(2, 1);
    assert_eq!(rig.blocks(), [11, 0, 13]);
    assert_eq!(rig.completion(CQ2_BASE, 0), (13, 1));
}

#[test]
fn a_doorbell_past_its_queue_is_ignored() {
    // A tail the head can never reach would spin the drain loop forever.
    let mut rig = Rig::with_pair(4);
    rig.stage(IO_SQ_BASE, 0, 0, 11);
    for tail in [QDEPTH, u16::MAX] {
        rig.doorbell(2, tail);
        rig.doorbell(0, tail);
    }
    assert_eq!(rig.blocks(), [0]);
    rig.doorbell(2, 1);
    assert_eq!(rig.blocks(), [11]);
    for head in [4, u16::MAX] {
        rig.doorbell(3, head);
        assert_eq!(rig.ctrl.cqs[1].as_ref().unwrap().head, 0);
    }
    // No such queue, unaligned, or past the last doorbell.
    for offset in [8 * 4, 9 * 4, 9, 10, REG_DOORBELL_END - REG_DOORBELL_BASE] {
        rig.ctrl.mmio_write(REG_DOORBELL_BASE + offset, 4, 5);
    }
    assert_eq!(rig.ctrl.sqs[1].as_ref().unwrap().tail_doorbell, 1);
}
