//! The sequence number in a guest `OK PUTCHUNK <seq>` reply is untrusted. One
//! that does not acknowledge the chunk on the wire is ignored, never computed
//! with: release builds keep overflow checks, so `seq + 1` on `usize::MAX`
//! panicked on the probe's main (CPU0) thread while it held the platform lock.

use super::*;
use crate::agent_console::agent_console_tests::tests::harness;

/// A chunked PUT whose `PUTDATA 0` is on the wire, awaiting its acknowledgement.
fn chunk_zero_in_flight(t0: Instant) -> AgentConsoleHarness {
    let mut h = harness();
    h.state = AgentConsoleState::Service;
    let bytes = vec![7u8; SHARE_PUT_DATA_CHUNK_BYTES * 2 + 1];
    h.in_flight = Some((share_put_req("big.bin".into(), bytes, 1, None), t0));
    h.handle_service_reply("OK PUTBEG", None, None, t0);
    assert!(h.service_line_scratch.starts_with("PUTDATA 0 "));
    h
}

fn chunk_progress(h: &AgentConsoleHarness) -> (usize, SharePutPhase, Instant) {
    match h.in_flight.as_ref() {
        Some((
            ServiceReq::SharePut {
                next_chunk, phase, ..
            },
            sent_at,
        )) => (*next_chunk, *phase, *sent_at),
        _ => panic!("the chunked PUT is no longer in flight"),
    }
}

#[test]
fn putchunk_ack_for_a_chunk_not_on_the_wire_is_ignored_even_at_usize_max() {
    let t0 = Instant::now();
    for seq in [usize::MAX.to_string(), "1".into(), "7".into()] {
        let mut h = chunk_zero_in_flight(t0);
        let sent = h.service_line_scratch.clone();
        let reply = format!("OK PUTCHUNK {seq}");
        h.handle_service_reply(&reply, None, None, t0 + Duration::from_millis(1));
        assert_eq!(chunk_progress(&h), (1, SharePutPhase::Chunk, t0), "{reply}");
        assert_eq!(
            h.service_line_scratch, sent,
            "{reply} put another line on the wire"
        );
        // The genuine acknowledgement still advances the same transfer.
        h.handle_service_reply("OK PUTCHUNK 0", None, None, t0 + Duration::from_millis(2));
        assert!(
            h.service_line_scratch.starts_with("PUTDATA 1 "),
            "after {reply}"
        );
        assert_eq!(chunk_progress(&h).0, 2, "after {reply}");
    }
}

/// A PUT that stalled and was sent again is answered twice: the second PUTOK arrived for the next
/// file, which then counted as in Windows though it was not.
#[test]
fn a_late_putok_of_another_file_confirms_nothing() {
    let t0 = Instant::now();
    let mut h = harness();
    h.state = AgentConsoleState::Service;
    let share = ShareState::new(ShareSync::new(1024), "/nonexistent".into(), "C:\\share".into(), Duration::from_secs(1));
    h.share = Some(share);
    h.in_flight = Some((share_put_req("b.txt".into(), b"new".to_vec(), 1, None), t0));
    let ok = |name: &str| format!("PUTOK {} 3", base64_encode(format!("C:\\share\\{name}").as_bytes()));
    h.handle_service_reply(&ok("a.txt"), None, None, t0);
    assert!(h.in_flight.is_some(), "a.txt's reply confirmed b.txt");
    let copy = base64_encode(b"b (Windows copy).txt");
    h.handle_service_reply(&format!("SHARECOPY {copy}"), None, None, t0);
    assert!(h.in_flight.is_some(), "a conflict notice confirmed b.txt");
    h.handle_service_reply(&ok("b.txt"), None, None, t0);
    assert!(h.in_flight.is_none());
}

/// The new agent learns the shared folder from a listing; a file sent before it could make a
/// folder that was renamed meanwhile again.
#[test]
fn an_agent_restart_lists_the_folder_before_the_put_goes_again() {
    let t0 = Instant::now();
    let mut h = chunk_zero_in_flight(t0);
    h.share = Some(ShareState::new(ShareSync::new(1024), "/nonexistent".into(), "C:\\share".into(), Duration::from_secs(1)));
    h.handle_service_reply("READY GUEST v3-share2 putdata", None, None, t0);
    let share: Vec<_> = h.queue.iter().filter(|req| is_share_req(req)).collect();
    assert!(matches!(share[..], [ServiceReq::ShareLs, ServiceReq::SharePut { .. }]));
}
