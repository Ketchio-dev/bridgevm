//! NSPasteboard poller state machine against a scripted backend (no real
//! pasteboard is touched).

use super::poller::EMPTY_REREADS;
use super::{HostClip, PasteboardBackend, Poller};

struct MockBackend {
    count: i64,
    text: Option<String>,
    set_success: bool,
}

impl MockBackend {
    fn new(count: i64, text: Option<&str>) -> Self {
        Self {
            count,
            text: text.map(str::to_owned),
            set_success: true,
        }
    }

    fn external_change(&mut self, count: i64, text: Option<&str>) {
        self.count = count;
        self.text = text.map(str::to_owned);
    }
}

impl PasteboardBackend for MockBackend {
    fn change_count(&mut self) -> i64 {
        self.count
    }

    fn get_string(&mut self) -> Option<String> {
        self.text.clone()
    }

    fn set_string(&mut self, text: &str) -> bool {
        if !self.set_success {
            return false;
        }
        self.count += 1;
        self.text = Some(text.to_owned());
        true
    }
}

#[test]
fn startup_content_emitted_exactly_once_on_first_tick() {
    let mut poller = Poller::new();
    let mut backend = MockBackend::new(7, Some("startup"));

    assert_eq!(poller.on_tick(&mut backend), Some("startup".to_owned()));
    assert_eq!(poller.on_tick(&mut backend), None);
}

#[test]
fn external_change_emits_once_and_unchanged_count_emits_nothing() {
    let mut poller = Poller::new();
    let mut backend = MockBackend::new(1, Some("old"));

    assert_eq!(poller.on_tick(&mut backend), Some("old".to_owned()));
    backend.external_change(2, Some("new"));

    assert_eq!(poller.on_tick(&mut backend), Some("new".to_owned()));
    assert_eq!(poller.on_tick(&mut backend), None);
}

#[test]
fn apply_set_does_not_echo_on_following_tick() {
    let mut poller = Poller::new();
    let mut backend = MockBackend::new(0, None);

    poller.apply_set(&mut backend, "guest");

    assert_eq!(poller.on_tick(&mut backend), None);
}

/// A name copied in Finder, or text from a PDF, is often decomposed (NFD): pasted in Windows, Korean
/// came out as loose jamo ("ㅎㅏㄴ").
#[test]
fn decomposed_mac_text_is_reported_composed() {
    let mut backend = MockBackend::new(1, Some("\u{1112}\u{1161}\u{11AB}\u{1100}\u{1173}\u{11AF}.txt"));
    assert_eq!(Poller::new().on_tick(&mut backend), Some("한글.txt".to_owned()));
}

/// The user copied on the Mac the text Windows sent: a copy all the same, which
/// clip_sync.rs skips while Windows still holds it.
#[test]
fn external_same_text_after_apply_set_is_reported() {
    let mut poller = Poller::new();
    let mut backend = MockBackend::new(0, None);

    poller.apply_set(&mut backend, "same");
    backend.external_change(backend.count + 1, Some("same"));

    assert_eq!(poller.on_tick(&mut backend), Some("same".to_owned()));
    assert_eq!(poller.on_tick(&mut backend), None);
}

#[test]
fn empty_string_content_is_never_emitted() {
    let mut poller = Poller::new();
    let mut backend = MockBackend::new(1, Some(""));

    assert_eq!(poller.on_tick(&mut backend), None);
    backend.external_change(2, Some(""));
    assert_eq!(poller.on_tick(&mut backend), None);
}

/// A password manager's auto-clear: the copy empties and stays empty. It is
/// reported once, as an empty clip, when the re-reads end; a pasteboard empty
/// from the start, or emptied again, never is.
#[test]
fn a_clear_that_stays_empty_is_reported_once() {
    let mut poller = Poller::new();
    let mut backend = MockBackend::new(1, None);
    for _ in 0..=2 * EMPTY_REREADS {
        assert_eq!(poller.on_tick_clip(&mut backend), None, "empty at startup");
    }
    backend.external_change(2, Some("secret"));
    assert!(poller.on_tick_clip(&mut backend).is_some());
    backend.external_change(3, None);
    for _ in 0..EMPTY_REREADS {
        assert_eq!(poller.on_tick_clip(&mut backend), None, "a copy may still be on its way");
    }
    assert_eq!(poller.on_tick_clip(&mut backend), Some(HostClip::default()));
    backend.external_change(4, None);
    for _ in 0..=2 * EMPTY_REREADS {
        assert_eq!(poller.on_tick_clip(&mut backend), None, "empty already");
    }
}

#[test]
fn failed_set_string_leaves_poller_state_unchanged() {
    let mut poller = Poller::new();
    let mut backend = MockBackend::new(1, Some("host"));

    assert_eq!(poller.on_tick(&mut backend), Some("host".to_owned()));
    backend.set_success = false;
    poller.apply_set(&mut backend, "guest");
    // The failed write must not be recorded as seen: a later real "guest"
    // copy on the Mac is still reported.
    backend.external_change(2, Some("guest"));

    assert_eq!(poller.on_tick(&mut backend), Some("guest".to_owned()));
}

/// `run()` drains queued set() requests before polling. A Mac copy made after
/// the last poll is newer than the queued guest text: it must survive and be
/// reported by the next poll, not be overwritten and lost.
#[test]
fn queued_set_does_not_overwrite_newer_host_copy() {
    let mut poller = Poller::new();
    let mut backend = MockBackend::new(1, Some("synced"));
    assert_eq!(poller.on_tick(&mut backend), Some("synced".to_owned()));

    backend.external_change(2, Some("host-new"));
    poller.apply_set(&mut backend, "guest-old");

    assert_eq!(backend.text.as_deref(), Some("host-new"));
    assert_eq!(poller.on_tick(&mut backend), Some("host-new".to_owned()));
}

/// A skipped guest write must still let the Mac text win, even when the
/// changeCount moved but the text equals what was last reported.
#[test]
fn skipped_set_re_reports_unchanged_host_text() {
    let mut poller = Poller::new();
    let mut backend = MockBackend::new(1, Some("host"));
    assert_eq!(poller.on_tick(&mut backend), Some("host".to_owned()));

    backend.external_change(2, Some("host"));
    poller.apply_set(&mut backend, "guest");

    assert_eq!(backend.text.as_deref(), Some("host"));
    assert_eq!(poller.on_tick(&mut backend), Some("host".to_owned()));
}

#[test]
fn set_after_observed_count_still_applies_without_echo() {
    let mut poller = Poller::new();
    let mut backend = MockBackend::new(1, Some("host"));
    assert_eq!(poller.on_tick(&mut backend), Some("host".to_owned()));

    poller.apply_set(&mut backend, "guest");

    assert_eq!(backend.text.as_deref(), Some("guest"));
    assert_eq!(poller.on_tick(&mut backend), None);
    backend.set_success = false;
    poller.apply_set(&mut backend, "lost");
    backend.external_change(backend.count + 1, Some("host-2"));
    assert_eq!(poller.on_tick(&mut backend), Some("host-2".to_owned()));
}

#[test]
fn a_copy_read_between_clear_and_write_is_reported_once_written() {
    // NSPasteboard: clearContents moves changeCount, setString does not.
    let mut poller = Poller::new();
    let mut backend = MockBackend::new(1, Some("old"));
    assert_eq!(poller.on_tick(&mut backend), Some("old".to_owned()));
    backend.external_change(2, None);
    assert_eq!(poller.on_tick(&mut backend), None);
    backend.text = Some("new".to_owned());
    assert_eq!(poller.on_tick(&mut backend), Some("new".to_owned()));
    assert_eq!(poller.on_tick(&mut backend), None);
}

#[test]
fn an_empty_pasteboard_is_read_again_only_for_a_while() {
    let mut poller = Poller::new();
    let mut backend = MockBackend::new(1, None);
    for _ in 0..=super::poller::EMPTY_REREADS {
        assert_eq!(poller.on_tick(&mut backend), None);
    }
    backend.text = Some("late".to_owned());
    assert_eq!(poller.on_tick(&mut backend), None, "a write long after the clear needs a new count");
}
