//! PRP decoding, and admin responses that cross a page.

use super::super::*;
use super::helpers::*;
use crate::fwcfg::GuestMemoryMut;

const LIST: u64 = MEM_BASE;
const CHAINED: u64 = MEM_BASE + PAGE_SIZE_U64;
const DATA: u64 = 0x8000_0000;

/// The spans of a `len`-byte transfer at `prps`, with `entries` in guest memory.
fn decode(
    prps: (u64, u64),
    len: usize,
    entries: impl IntoIterator<Item = (u64, u64)>,
) -> Option<Vec<(u64, usize)>> {
    let mut mem = FakeMem::new(MEM_BASE, 2 * PAGE_SIZE);
    for (at, entry) in entries {
        assert!(mem.write_bytes(at, &entry.to_le_bytes()));
    }
    let cmd = SubmissionEntry {
        prp1: prps.0,
        prp2: prps.1,
        ..Default::default()
    };
    let mut spans = vec![(1, 1)];
    let decoded = prp_spans_into(&cmd, len, &mem, &mut spans, &mut [0; PAGE_SIZE]);
    assert_eq!(spans.remove(0), (1, 1));
    assert!(decoded || spans.is_empty(), "a failure leaves no span");
    decoded.then_some(spans)
}

fn page(index: u64) -> u64 {
    DATA + index * PAGE_SIZE_U64
}

#[test]
fn prp_pointers_decode_directly_through_a_list_and_through_a_chained_list() {
    let part = PAGE_SIZE - 0x200;
    assert_eq!(
        decode((DATA + 0x200, 0), part, []),
        Some(vec![(DATA + 0x200, part)])
    );
    assert_eq!(
        decode((DATA + 0x200, page(5)), PAGE_SIZE, []),
        Some(vec![(DATA + 0x200, part), (page(5), 0x200)])
    );
    // A list may start inside a page.
    let entries = [(LIST + 0x80, page(3)), (LIST + 0x88, page(9))];
    assert_eq!(
        decode((DATA, LIST + 0x80), 2 * PAGE_SIZE + 512, entries),
        Some(vec![
            (DATA, PAGE_SIZE),
            (page(3), PAGE_SIZE),
            (page(9), 512)
        ])
    );
    // The last entry of a full list page points at the next one.
    let first = (0..511).map(|i| (LIST + i * 8, page(i + 1)));
    let chain = [(LIST + 511 * 8, CHAINED)];
    let second = (0..2).map(|i| (CHAINED + i * 8, page(i + 512)));
    assert_eq!(
        decode(
            (DATA, LIST),
            514 * PAGE_SIZE,
            first.chain(chain).chain(second)
        ),
        Some((0..514).map(|i| (page(i), PAGE_SIZE)).collect())
    );
}

#[test]
fn a_bad_prp_pointer_fails_the_whole_transfer() {
    let two = 2 * PAGE_SIZE;
    let three = 3 * PAGE_SIZE;
    let good = (LIST, page(1));
    let unbacked = MEM_BASE + 2 * PAGE_SIZE_U64;
    for (what, prps, len, entries) in [
        ("no first page", (0, 0), 512, vec![]),
        ("no second page", (DATA, 0), two, vec![]),
        ("unaligned second page", (DATA, page(1) + 8), two, vec![]),
        ("unaligned list", (DATA, LIST + 4), three, vec![good]),
        ("unbacked list", (DATA, unbacked), three, vec![]),
        ("missing entry", (DATA, LIST), three, vec![good]),
        (
            "unaligned entry",
            (DATA, LIST),
            three,
            vec![good, (LIST + 8, page(2) + 8)],
        ),
        (
            "unaligned chain",
            (DATA, LIST + 0xff8),
            three,
            vec![(LIST + 0xff8, CHAINED + 8)],
        ),
    ] {
        assert_eq!(decode(prps, len, entries), None, "{what}");
    }
}

#[test]
fn neighbouring_spans_become_one_segment() {
    let mut out = Vec::new();
    let spans = [
        (0x1000, 0x1000),
        (0x2000, 0x1000),
        (0x5000, 0x1000),
        (0x6000, 0),
        (0x6000, 0x800),
    ];
    coalesce_spans_into(&spans, &mut out);
    assert_eq!(out, [(0x1000, 0x2000), (0x5000, 0x1800)]);
    // Guest addresses at the top of the space do not overflow.
    out.clear();
    coalesce_spans_into(&[(u64::MAX - 0xfff, 0x1000), (0, 0x1000)], &mut out);
    assert_eq!(out.len(), 2);
}

#[test]
fn admin_responses_follow_prp2_across_a_page_and_report_a_bad_one() {
    let first = DATA_BASE + PAGE_SIZE_U64 - 8;
    let second = DATA_BASE + 4 * PAGE_SIZE_U64;
    let log = |page: u8| u32::from(page) | (512 / 4 - 1) << 16;
    for (opcode, nsid, words, len) in [
        (
            ADMIN_OP_IDENTIFY,
            1,
            [IDENTIFY_CNS_NAMESPACE, 0, 0],
            PAGE_SIZE,
        ),
        (
            ADMIN_OP_IDENTIFY,
            0,
            [IDENTIFY_CNS_CONTROLLER, 0, 0],
            PAGE_SIZE,
        ),
        (
            ADMIN_OP_IDENTIFY,
            0,
            [IDENTIFY_CNS_ACTIVE_NAMESPACE_LIST, 0, 0],
            PAGE_SIZE,
        ),
        (
            ADMIN_OP_IDENTIFY,
            1,
            [IDENTIFY_CNS_NAMESPACE_DESCRIPTOR_LIST, 0, 0],
            PAGE_SIZE,
        ),
        (
            ADMIN_OP_GET_LOG_PAGE,
            0,
            [log(LOG_PAGE_SMART_HEALTH), 0, 0],
            512,
        ),
        (
            ADMIN_OP_GET_LOG_PAGE,
            0,
            [log(LOG_PAGE_FIRMWARE_SLOT_INFO), 0, 0],
            512,
        ),
        (ADMIN_OP_SECURITY_RECV, 0, [0, 10, 0], 10),
        (
            ADMIN_OP_GET_FEATURES,
            0,
            [u32::from(FEATURE_AUTONOMOUS_POWER_STATE_TRANSITION), 0, 0],
            256,
        ),
    ] {
        let run = |prp1, prp2| {
            let (mut ctrl, mut mem) = enabled_controller_with_mem_len(0x10000);
            mem.write_bytes(DATA_BASE, &[0xa5; 6 * PAGE_SIZE]);
            let sqe = encode_sqe_with_prps(opcode, 1, nsid, prp1, prp2, words);
            submit_admin(&mut ctrl, &mut mem, 0, &sqe);
            (completion_status(&read_completion(&mem, ACQ_BASE, 0)), mem)
        };
        let (status, whole) = run(DATA_BASE, 0);
        assert_eq!(status, SC_SUCCESS);
        let expected = whole.read_bytes(DATA_BASE, len).unwrap();
        let (status, split) = run(first, second);
        assert_eq!(status, SC_SUCCESS);
        assert_eq!(split.read_bytes(first, 8).unwrap(), expected[..8]);
        assert_eq!(split.read_bytes(second, len - 8).unwrap(), expected[8..]);
        // Nothing lands outside the two spans.
        assert_eq!(split.read_bytes(first + 8, 8).unwrap(), [0xa5; 8]);
        assert_eq!(
            split.read_bytes(second + len as u64 - 8, 8).unwrap(),
            [0xa5; 8]
        );
        for bad in [0, second + 8, MEM_BASE + 0x10000] {
            assert_eq!(
                run(first, bad).0,
                SC_INVALID_FIELD,
                "{opcode:#x} prp2={bad:#x}"
            );
        }
    }
}
