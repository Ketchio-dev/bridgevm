//! What Identify, the logs, features and the security probe tell the guest.

use super::super::*;
use super::helpers::*;
use crate::fwcfg::GuestMemoryMut;

/// An enabled controller and the next free admin slot.
struct Admin(NvmeController, FakeMem, u16);

impl Admin {
    fn new() -> Self {
        let (ctrl, mem) = enabled_controller();
        Self(ctrl, mem, 0)
    }

    /// Status, completion DW0 and the page at `DATA_BASE` after a command.
    fn run(&mut self, opcode: u8, nsid: u32, cdw10: u32, cdw11: u32) -> (u16, u32, Vec<u8>) {
        let Self(ctrl, mem, slot) = self;
        mem.write_bytes(DATA_BASE, &[0xaa; PAGE_SIZE]);
        let sqe = encode_sqe(opcode, *slot, nsid, DATA_BASE, cdw10, cdw11, 0);
        submit_admin(ctrl, mem, *slot, &sqe);
        let cqe = read_completion(mem, ACQ_BASE, *slot);
        assert_eq!(u16::from_le_bytes([cqe[12], cqe[13]]), *slot);
        *slot += 1;
        let data = mem.read_bytes(DATA_BASE, PAGE_SIZE).unwrap();
        (completion_status(&cqe), completion_dw0(&cqe), data)
    }

    fn data(&mut self, opcode: u8, nsid: u32, cdw10: u32, cdw11: u32) -> Vec<u8> {
        let (status, _, data) = self.run(opcode, nsid, cdw10, cdw11);
        assert_eq!(status, SC_SUCCESS);
        data
    }
}

fn word(data: &[u8], at: usize) -> u32 {
    u32::from_le_bytes(data[at..at + 4].try_into().unwrap())
}

#[test]
fn identify_controller_describes_what_the_controller_does() {
    let id = Admin::new().data(ADMIN_OP_IDENTIFY, 0, IDENTIFY_CNS_CONTROLLER, 0);
    assert_eq!(id[256] & 1, 1, "OACS: Security Send/Receive");
    assert_eq!(id[259], MAX_ASYNC_EVENT_REQUESTS - 1, "AERL");
    assert_eq!((id[512], id[513]), (0x66, 0x44), "queue entry sizes");
    assert_eq!(word(&id, 516), MAX_NSID);
    assert_eq!(id[525], VWC_IDENTIFY_CAPABILITIES);
    // Linux warns about a missing or unterminated name.
    assert!(id[768..].starts_with(b"nqn.2026-06.dev.bridgevm:bridgevm-hvf:nvme0\0"));
    // The NVM command set has nothing to add; the others do not exist.
    let mut admin = Admin::new();
    let set = IDENTIFY_CNS_COMMAND_SET_CONTROLLER;
    assert_eq!(admin.data(ADMIN_OP_IDENTIFY, 0, set, 0), [0; PAGE_SIZE]);
    assert_eq!(
        admin.run(ADMIN_OP_IDENTIFY, 0, set, 0xff << 24).0,
        SC_INVALID_FIELD
    );
}

#[test]
fn each_namespace_is_listed_with_its_own_size_and_stable_identifiers() {
    let mut admin = Admin::new();
    let list = IDENTIFY_CNS_ACTIVE_NAMESPACE_LIST;
    let ids = admin.data(ADMIN_OP_IDENTIFY, 0, list, 0);
    assert_eq!((word(&ids, 0), word(&ids, 4)), (NSID, 0));
    assert_eq!(admin.data(ADMIN_OP_IDENTIFY, NSID, list, 0), [0; PAGE_SIZE]);

    admin.0.attach_second_namespace(2 << 20);
    let ids = admin.data(ADMIN_OP_IDENTIFY, 0, list, 0);
    assert_eq!(
        (word(&ids, 0), word(&ids, 4), word(&ids, 8)),
        (NSID, NSID2, 0)
    );
    for (nsid, bytes, uuid) in [(NSID, 1 << 20, NS_UUID), (NSID2, 2 << 20, NS2_UUID)] {
        let ns = admin.data(ADMIN_OP_IDENTIFY, nsid, IDENTIFY_CNS_NAMESPACE, 0);
        assert_eq!(word(&ns, 0), bytes / LBA_SIZE as u32);
        assert_eq!(ns[130], 9, "512-byte blocks");
        let (nguid, eui64, _) = namespace_identifiers(nsid);
        assert_eq!((&ns[104..120], &ns[120..128]), (&nguid[..], &eui64[..]));
        let ids = IDENTIFY_CNS_NAMESPACE_DESCRIPTOR_LIST;
        let ids = admin.data(ADMIN_OP_IDENTIFY, nsid, ids, 0);
        let expected = [
            &[3, 16, 0, 0],
            &uuid[..],
            &[2, 16, 0, 0],
            &nguid,
            &[1, 8, 0, 0],
            &eui64,
        ];
        assert_eq!(ids[..52], expected.concat());
        assert_eq!(ids[52..56], [0; 4]);
    }
    // The first block past NSID 1 is still inside NSID 2.
    let past = SubmissionEntry {
        cdw10: (1 << 20) / LBA_SIZE as u32,
        ..Default::default()
    };
    assert!(transfer_range(&past, 1 << 20).is_none());
    assert!(transfer_range(&past, 2 << 20).is_some());
}

#[test]
fn the_logs_windows_and_linux_read_are_there_and_others_are_refused() {
    let mut admin = Admin::new();
    let mut log = |page: u8| {
        let whole = (PAGE_SIZE as u32 / 4 - 1) << 16;
        admin.run(ADMIN_OP_GET_LOG_PAGE, u32::MAX, whole | u32::from(page), 0)
    };
    let (_, _, smart) = log(LOG_PAGE_SMART_HEALTH);
    assert_eq!(
        smart[..4],
        [0, 44, 1, 100],
        "no warning, 300 K, all spares left"
    );
    let (_, _, slots) = log(LOG_PAGE_FIRMWARE_SLOT_INFO);
    assert_eq!(slots[0], 1);
    assert!(slots[8..72].starts_with(b"BridgeVM NVMe firmware slot 1"));
    let (_, _, effects) = log(LOG_PAGE_COMMAND_EFFECTS);
    for opcode in [
        ADMIN_OP_GET_LOG_PAGE,
        ADMIN_OP_IDENTIFY,
        ADMIN_OP_SECURITY_RECV,
    ] {
        assert_eq!(word(&effects, usize::from(opcode) * 4), CMD_EFFECT_CSUPP);
    }
    let changes = CMD_EFFECT_CSUPP | CMD_EFFECT_LBCC;
    for (opcode, effect) in [
        (NVM_OP_FLUSH, changes),
        (NVM_OP_WRITE, changes),
        (NVM_OP_READ, CMD_EFFECT_CSUPP),
    ] {
        assert_eq!(word(&effects, 1024 + usize::from(opcode) * 4), effect);
    }
    let (status, _, data) = log(0xc0);
    assert_eq!((status, data[0]), (SC_INVALID_FIELD_DNR, 0xaa));
}

#[test]
fn security_receive_lists_no_protocol_but_itself() {
    let mut admin = Admin::new();
    let list = admin.data(ADMIN_OP_SECURITY_RECV, 0, 0, 10);
    assert_eq!(list[..11], [0, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0xaa]);
    let spdm = 0xe8 << 24;
    for (opcode, cdw10, len) in [
        (ADMIN_OP_SECURITY_RECV, 0, 9),
        (ADMIN_OP_SECURITY_RECV, 1 << 8, 10),
        (ADMIN_OP_SECURITY_RECV, spdm, 10),
        (ADMIN_OP_SECURITY_SEND, spdm, 0),
    ] {
        assert_eq!(admin.run(opcode, 0, cdw10, len).0, SC_INVALID_FIELD_DNR);
    }
}

#[test]
fn the_queue_count_is_the_same_whatever_the_guest_asks_for() {
    let mut admin = Admin::new();
    let feature = u32::from(FEATURE_NUMBER_OF_QUEUES);
    let granted = u32::from(MAX_IO_QUEUE_PAIRS - 1) * 0x1_0001;
    for asked in [0, 0x3_0003, 0x5_0001, 0xfffe_fffe] {
        let (status, count, _) = admin.run(ADMIN_OP_SET_FEATURES, 0, feature, asked);
        assert_eq!((status, count), (SC_SUCCESS, granted));
    }
    assert_eq!(admin.run(ADMIN_OP_GET_FEATURES, 0, feature, 0).1, granted);
}

#[test]
fn the_write_cache_feature_reads_back_and_unknown_features_are_refused() {
    let mut admin = Admin::new();
    let cache = u32::from(FEATURE_VOLATILE_WRITE_CACHE);
    let select = |what| cache | what << GET_FEATURE_SELECT_SHIFT;
    let mut get = |cdw10| admin.run(ADMIN_OP_GET_FEATURES, 0, cdw10, 0);
    assert_eq!(get(cache).1, 1, "on at first");
    assert_eq!(get(select(GET_FEATURE_SELECT_DEFAULT)).1, 0);
    assert_eq!(get(select(GET_FEATURE_SELECT_SAVED)).1, 0);
    let capabilities = get(select(GET_FEATURE_SELECT_CAPABILITIES)).1;
    assert_eq!(capabilities, FEATURE_CAP_CHANGEABLE);
    assert_eq!(get(0xd0).0, SC_INVALID_FIELD_DNR);
    let mut admin = Admin::new();
    for on in [0, 1] {
        assert_eq!(admin.run(ADMIN_OP_SET_FEATURES, 0, cache, on).0, SC_SUCCESS);
        assert_eq!(admin.run(ADMIN_OP_GET_FEATURES, 0, cache, 0).1, on);
    }
}
