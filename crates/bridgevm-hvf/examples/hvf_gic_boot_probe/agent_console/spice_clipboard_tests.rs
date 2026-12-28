//! Text both ways as spice-vdagent asks for it; no Mac pasteboard is touched.

use super::*;
use host_pasteboard::HostClip;

fn sent(out: &[u8]) -> Vec<(u32, Vec<u8>)> {
    let mut reader = SpiceClipboard::new(|| unreachable!());
    reader.chunks = out.to_vec();
    reader.read_chunks();
    assert!(reader.chunks.is_empty() && reader.message.is_empty());
    reader.messages.into_iter().map(|message| match message {
        Incoming::Message(kind, data) => (kind, data),
        Incoming::OversizedText => panic!("oversized outbound text"),
    }).collect()
}

fn guest(clipboard: &mut SpiceClipboard, kind: u32, data: &[u8]) -> Vec<(u32, Vec<u8>)> {
    let mut rx = Vec::new();
    message(
        &mut |bytes| {
            rx.extend_from_slice(&(bytes.len() as u32).to_le_bytes());
            rx.extend_from_slice(bytes);
        },
        kind,
        data,
    );
    clipboard.take_inbound(&mut rx);
    step(clipboard)
}

fn step(clipboard: &mut SpiceClipboard) -> Vec<(u32, Vec<u8>)> {
    let mut out = Vec::new();
    clipboard.advance(Instant::now(), &mut |bytes| out.extend_from_slice(bytes));
    sent(&out)
}

fn text(body: &str) -> Vec<u8> {
    let mut data = words(&[0, UTF8_TEXT]);
    data.extend_from_slice(body.as_bytes());
    data
}

/// One test: the switch is the process's.
#[test]
fn text_goes_both_ways_and_stays_put_while_sharing_is_off() {
    SHARED.store(true, Ordering::Release);
    let (pasteboard, mut mac) = HostPasteboard::test_pair();
    let mut clipboard = SpiceClipboard::new(|| HostPasteboard::test_pair().0);
    clipboard.pasteboard = Some(pasteboard);
    assert_eq!(step(&mut clipboard), [(ANNOUNCE_CAPABILITIES, words(&[1, OUR_CAPS]))]);

    // Copied on the Mac before the agent runs: offered once it does.
    let long = "가".repeat(3000);
    mac.report(long.clone());
    assert_eq!(step(&mut clipboard), []);
    let caps = words(&[1, 0xffff_ffff]);
    let offer = (CLIPBOARD_GRAB, words(&[0, UTF8_TEXT]));
    let answer = (ANNOUNCE_CAPABILITIES, words(&[0, OUR_CAPS]));
    assert_eq!(guest(&mut clipboard, ANNOUNCE_CAPABILITIES, &caps), [answer, offer]);
    let ask = words(&[0, UTF8_TEXT]);
    assert_eq!(guest(&mut clipboard, CLIPBOARD_REQUEST, &ask), [(CLIPBOARD, text(&long))]);

    // Copied in Linux: asked for, and written. What is only marked is not.
    assert_eq!(guest(&mut clipboard, CLIPBOARD_GRAB, &words(&[1, UTF8_TEXT])), []);
    assert_eq!(guest(&mut clipboard, CLIPBOARD_GRAB, &ask), [(CLIPBOARD_REQUEST, ask.clone())]);
    guest(&mut clipboard, CLIPBOARD, &text(&long));
    guest(&mut clipboard, CLIPBOARD, &text("not asked for"));
    assert_eq!(mac.take_sets(), [long]);

    // A skipped text answers the request too. A later unsolicited reply isn't the user's next copy.
    let big = "x".repeat(GUEST_CLIP_MAX_BYTES + 1);
    guest(&mut clipboard, CLIPBOARD_GRAB, &ask);
    guest(&mut clipboard, CLIPBOARD, &text(&big));
    guest(&mut clipboard, CLIPBOARD, &text("late"));
    assert!(mac.take_sets().is_empty());
    assert!(clipboard.warned);
    guest(&mut clipboard, CLIPBOARD_GRAB, &ask);
    guest(&mut clipboard, CLIPBOARD, &text("next"));
    assert_eq!(mac.take_sets(), ["next"]);
    assert!(!clipboard.warned);

    // A Mac copy over the limit must withdraw the previous offer, not resend stale text.
    mac.report("old".into());
    step(&mut clipboard);
    mac.report(big);
    assert_eq!(step(&mut clipboard), [(CLIPBOARD_RELEASE, words(&[0]))]);
    assert_eq!(guest(&mut clipboard, CLIPBOARD_REQUEST, &ask), [(CLIPBOARD, words(&[0, NO_DATA]))]);
    assert!(clipboard.warned);

    // An agent that ends inside a message, then a new one; short messages.
    let mut rx = words(&[12]);
    rx.extend(words(&[CLIENT_PORT, 40, PROTOCOL]));
    rx.extend(words(&[0]));
    clipboard.take_inbound(&mut rx);
    assert_eq!(guest(&mut clipboard, ANNOUNCE_CAPABILITIES, &words(&[0, OUR_CAPS])), []);
    assert_eq!(guest(&mut clipboard, CLIPBOARD_GRAB, &[0]), []);

    // A Mac copy without text takes the offer back.
    mac.report("secret".into());
    assert_eq!(step(&mut clipboard).len(), 1);
    mac.report_clip(HostClip::default());
    assert_eq!(step(&mut clipboard), [(CLIPBOARD_RELEASE, words(&[0]))]);

    // Off: nothing is offered, answered or written.
    mac.report("secret".into());
    step(&mut clipboard);
    SHARED.store(false, Ordering::Release);
    assert_eq!(step(&mut clipboard), [(CLIPBOARD_RELEASE, words(&[0]))]);
    assert_eq!(guest(&mut clipboard, CLIPBOARD_REQUEST, &ask), []);
    assert_eq!(guest(&mut clipboard, CLIPBOARD_GRAB, &ask), []);
}

#[test]
fn a_message_over_the_limit_is_skipped_and_the_next_one_read() {
    let mut clipboard = SpiceClipboard::new(|| unreachable!());
    let mut big = vec![0; GUEST_CLIP_MAX_BYTES + 9];
    big[4] = UTF8_TEXT as u8;
    for data in [&big[..], b"next"] {
        message(&mut |bytes| clipboard.chunks.extend_from_slice(bytes), CLIPBOARD, data);
    }
    let rest = clipboard.chunks.split_off(8 + MESSAGE_HEADER + 1);
    clipboard.read_chunks();
    assert!(clipboard.messages.is_empty());
    clipboard.chunks = rest;
    clipboard.read_chunks();
    assert_eq!(clipboard.messages, [Incoming::OversizedText, Incoming::Message(CLIPBOARD, b"next".to_vec())]);
}

#[test]
fn a_long_message_in_one_chunk_is_read_as_its_bytes_come() {
    let mut clipboard = SpiceClipboard::new(|| unreachable!());
    let long = text(&"x".repeat(200_000));
    let mut whole = words(&[CLIENT_PORT, (MESSAGE_HEADER + long.len()) as u32, PROTOCOL, CLIPBOARD, 0, 0, long.len() as u32]);
    whole.extend_from_slice(&long);
    for bytes in whole.chunks(3000) {
        clipboard.chunks.extend_from_slice(bytes);
        clipboard.read_chunks();
    }
    assert_eq!(clipboard.messages, [Incoming::Message(CLIPBOARD, long)]);
}

/// A guest may ask far faster than it reads.
#[test]
fn one_step_answers_one_question_and_takes_no_more_until_all_are_answered() {
    let mut clipboard = SpiceClipboard::new(|| HostPasteboard::test_pair().0);
    clipboard.greeted = true;
    let ask = |clipboard: &mut SpiceClipboard| {
        let mut rx = Vec::new();
        let mut frame = Vec::new();
        for _ in 0..3 {
            message(&mut |bytes| frame.extend_from_slice(bytes), ANNOUNCE_CAPABILITIES, &words(&[1, OUR_CAPS]));
        }
        rx.extend_from_slice(&(frame.len() as u32).to_le_bytes());
        rx.extend(frame);
        clipboard.take_inbound(&mut rx)
    };
    assert!(ask(&mut clipboard) > 0);
    for _ in 0..3 {
        assert_eq!(ask(&mut clipboard), 0);
        let mut out = Vec::new();
        clipboard.advance(Instant::now(), &mut |bytes| out.extend_from_slice(bytes));
        assert_eq!(sent(&out).len(), 1);
    }
    assert!(ask(&mut clipboard) > 0);
}

/// The VM was suspended while Linux sent a long text: only its end comes here.
#[test]
fn the_end_of_a_message_begun_before_a_suspend_is_dropped() {
    let mut whole = Vec::new();
    message(&mut |bytes| whole.extend_from_slice(bytes), CLIPBOARD, &text(&"text".repeat(1024)));
    // From inside a chunk, and from the start of one.
    for end in [&whole[500..], &whole[8 + CHUNK_MAX..]] {
        let mut clipboard = SpiceClipboard::new(|| unreachable!());
        clipboard.chunks = end.to_vec();
        clipboard.read_chunks();
        message(&mut |bytes| clipboard.chunks.extend_from_slice(bytes), CLIPBOARD, b"next");
        clipboard.read_chunks();
        assert_eq!(clipboard.messages, [Incoming::Message(CLIPBOARD, b"next".to_vec())]);
    }
}

/// A restart of Linux uses the launch options again.
#[test]
fn the_last_switch_in_the_control_file_counts() {
    assert_eq!(last_switch("BVCLIPSYNC on\nBVQGA shutdown\nBVCLIPSYNC off\n"), Some(false));
    assert_eq!(last_switch("BVCLIPSYNC off\nBVCLIPSYNC on\n"), Some(true));
    assert_eq!(last_switch("BVQGA shutdown\n"), None);
}
