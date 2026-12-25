//! A guest folder past the listing limit (share-bigloss-20261111: 4200 files): while its
//! listing is refused for its size the host cannot tell a newer Windows edit, so nothing goes
//! over a guest copy; once a listing is applied the share goes on as before.

use super::adopt_tests::{new_session, vars};
use super::*;

/// `count` more Windows entries (folders, which the share does not fetch).
fn bulk(guest: &mut NtfsGuest, count: usize) {
    guest.bulk = (0..count).map(|i| format!("bulk\\d{i}|0|1|m0\n")).collect();
}

/// Windows entries enough to take the guest listing past its entry limit.
fn grow(guest: &mut NtfsGuest) {
    bulk(guest, share_sync::MAX_LISTING_ENTRIES);
}

fn shrink(guest: &mut NtfsGuest) {
    guest.bulk.clear();
}

fn paused(reason: &str, limit: usize) -> [String; 1] {
    [format!("BVAGENT SHARE paused {reason} limit={limit}")]
}

fn sorted(names: &[String]) -> Vec<String> {
    let mut names = names.to_vec();
    names.sort();
    names
}

#[test]
fn a_new_session_whose_first_listing_is_too_large_sends_nothing_over_a_windows_edit() {
    // Live (share-bigloss-20261111 boot 2): every Mac file was sent again and the edit was lost.
    let mut rig = Rig::new("too-large-new-session");
    let vars = vars(&rig);
    new_session(&mut rig, Some(&vars));
    std::fs::write(rig.dir.join("a.txt"), b"alpha").unwrap();
    std::fs::write(rig.dir.join("b.txt"), b"beta").unwrap();
    rig.run(12);
    assert_eq!(sorted(&rig.guest.puts), ["a.txt", "b.txt"]);
    // The guest folder grows past the limit and Windows edits a file; the VM starts again.
    grow(&mut rig.guest);
    rig.guest.write("a.txt", b"windows edit");
    new_session(&mut rig, Some(&vars));
    std::fs::write(rig.dir.join("new on mac.txt"), b"new").unwrap();
    let sent = rig.guest.puts.len();
    let _ = ShareState::take_pause_lines();
    rig.run(16);
    assert_eq!(rig.guest.puts[sent..], [] as [String; 0], "sent while the guest listing was refused");
    assert_eq!(rig.guest.content("a.txt"), Some(&b"windows edit"[..]));
    assert_eq!(rig.host("a.txt").as_deref(), Some(&b"alpha"[..]));
    assert!(rig.guest.gets.is_empty());
    assert_eq!(ShareState::take_pause_lines(), paused("too-many-entries", share_sync::MAX_LISTING_ENTRIES));
}

#[test]
fn a_new_session_with_5000_guest_entries_adopts_the_mac_files_and_fetches_a_windows_edit() {
    // Paused at the first limit, 4096 entries (share-bigloss-20261111: 4200 files): the edit
    // never reached the Mac.
    let mut rig = Rig::new("5000-entries");
    let vars = vars(&rig);
    new_session(&mut rig, Some(&vars));
    std::fs::write(rig.dir.join("a.txt"), b"alpha").unwrap();
    std::fs::write(rig.dir.join("b.txt"), b"beta").unwrap();
    rig.run(12);
    assert_eq!(sorted(&rig.guest.puts), ["a.txt", "b.txt"]);
    let _ = ShareState::take_pause_lines();
    bulk(&mut rig.guest, 5000);
    rig.guest.write("a.txt", b"windows edit");
    let edited = std::fs::metadata(rig.dir.join("a.txt")).unwrap().modified().unwrap();
    let edited = edited.duration_since(std::time::UNIX_EPOCH).unwrap().as_millis() + 60_000;
    rig.guest.stamps.insert("A.TXT".into(), edited);
    rig.run(8);
    assert_eq!(rig.host("a.txt").as_deref(), Some(&b"windows edit"[..]));
    // The next boot: nothing is sent again.
    new_session(&mut rig, Some(&vars));
    let sent = rig.guest.puts.len();
    rig.run(16);
    assert!(ShareState::take_pause_lines().is_empty(), "a 5000-entry listing paused the share");
    assert_eq!(rig.guest.puts[sent..], [] as [String; 0], "copies of the same size and time were sent again");
    assert_eq!(rig.guest.content("a.txt"), Some(&b"windows edit"[..]));
    assert_eq!(rig.host("a.txt").as_deref(), Some(&b"windows edit"[..]));
    rig.assert_settled();
}

#[test]
fn a_listing_reply_past_the_line_bound_pauses_the_share_and_ends_the_request() {
    // Discarded unread, it left the listing overdue and the share neither paused nor listed.
    let mut rig = Rig::synced("line-too-long", "a.txt", b"one");
    let _ = ShareState::take_pause_lines();
    rig.h.in_flight = Some((ServiceReq::ShareLs, rig.now));
    rig.h.share.as_mut().unwrap().last_poll = Some(rig.now);
    rig.h.inbound_scratch = b"LSOK ".to_vec();
    rig.h.inbound_scratch.resize(crate::agent_console::harness_protocol::MAX_AGENT_LINE_BYTES + 2, b'A');
    rig.h.advance(rig.now, &mut |_| {});
    assert_eq!(ShareState::take_pause_lines(), paused("too-many-bytes", share_sync::MAX_LISTING_BYTES));
    assert!(!matches!(rig.h.in_flight, Some((ServiceReq::ShareLs, _))), "the listing still waits");
    // The rest of the line is dropped up to its newline; the next reply is read as before.
    rig.h.in_flight = Some((ServiceReq::Ping, rig.now));
    rig.h.inbound_scratch = b"AAAA\nPONG\n".to_vec();
    rig.h.advance(rig.now, &mut |_| {});
    assert!(!matches!(rig.h.in_flight, Some((ServiceReq::Ping, _))), "the reply after it was lost");
}

#[test]
fn a_mac_edit_or_deletion_while_the_listing_is_too_large_waits_and_then_syncs() {
    let mut rig = Rig::new("too-large-mac-edit");
    std::fs::write(rig.dir.join("a.txt"), b"one").unwrap();
    std::fs::write(rig.dir.join("b.txt"), b"two").unwrap();
    rig.run(12);
    assert_eq!(rig.guest.content("b.txt"), Some(&b"two"[..]));
    let _ = ShareState::take_pause_lines();
    grow(&mut rig.guest);
    rig.run(3);
    assert_eq!(ShareState::take_pause_lines(), paused("too-many-entries", share_sync::MAX_LISTING_ENTRIES));
    let sent = rig.guest.puts.len();
    std::fs::write(rig.dir.join("a.txt"), b"mac edit").unwrap();
    std::fs::remove_file(rig.dir.join("b.txt")).unwrap();
    rig.run(16);
    assert_eq!(rig.guest.puts[sent..], [] as [String; 0], "sent while the guest listing was refused");
    assert_eq!(rig.guest.content("a.txt"), Some(&b"one"[..]));
    assert_eq!(rig.guest.content("b.txt"), Some(&b"two"[..]), "deleted while the guest listing was refused");
    assert!(ShareState::take_pause_lines().is_empty(), "printed again while still paused");
    // The guest folder gets smaller: its listing is applied and the Mac changes go as before.
    shrink(&mut rig.guest);
    rig.run(16);
    assert_eq!(ShareState::take_pause_lines(), ["BVAGENT SHARE resumed"]);
    assert_eq!(rig.guest.content("a.txt"), Some(&b"mac edit"[..]));
    assert_eq!(rig.guest.content("b.txt"), None);
    rig.assert_settled();
}

#[test]
fn an_applied_listing_after_a_too_large_one_adopts_the_copies_both_sides_hold() {
    let mut rig = Rig::new("too-large-then-adopt");
    std::fs::write(rig.dir.join("a.txt"), b"alpha").unwrap();
    std::fs::write(rig.dir.join("b.txt"), b"beta").unwrap();
    rig.run(12);
    grow(&mut rig.guest);
    new_session(&mut rig, None);
    let sent = rig.guest.puts.len();
    rig.run(8);
    assert_eq!(rig.guest.puts[sent..], [] as [String; 0], "sent while the guest listing was refused");
    shrink(&mut rig.guest);
    rig.run(16);
    assert_eq!(rig.guest.puts[sent..], [] as [String; 0], "copies of the same size and time were sent again");
    rig.assert_settled();
    // Recorded by that listing: a Mac edit is sent.
    std::fs::write(rig.dir.join("a.txt"), b"alpha 2").unwrap();
    rig.run(8);
    assert_eq!(rig.guest.content("a.txt"), Some(&b"alpha 2"[..]));
}

#[test]
fn a_fresh_guest_without_the_folder_gets_it_and_then_every_mac_file() {
    let mut rig = Rig::new("fresh-guest");
    let _ = ShareState::take_pause_lines();
    rig.guest.root_missing = true;
    std::fs::write(rig.dir.join("a.txt"), b"alpha").unwrap();
    std::fs::write(rig.dir.join("b.txt"), b"beta").unwrap();
    rig.run(12);
    assert!(!rig.guest.root_missing, "the guest folder was not created");
    assert_eq!(sorted(&rig.guest.puts), ["a.txt", "b.txt"]);
    rig.assert_settled();
    assert_eq!(ShareState::take_pause_lines(), [] as [String; 0], "the app said sync paused");
}

#[test]
fn a_fresh_guest_that_can_not_list_its_folder_says_so_once_until_a_listing_is_applied() {
    // A folder Windows denies access to: making it changes nothing, and each poll only added an
    // ls-error line to run.log while every Mac file waited.
    let mut rig = Rig::new("fresh-guest-denied");
    let _ = ShareState::take_pause_lines();
    rig.guest.ls_error = true;
    std::fs::write(rig.dir.join("a.txt"), b"alpha").unwrap();
    rig.run(12);
    assert!(rig.guest.puts.is_empty(), "{:?}", rig.guest.puts);
    assert_eq!(ShareState::take_pause_lines(), ["BVAGENT SHARE paused windows-folder-unreadable C:\\share"]);
    rig.guest.ls_error = false;
    rig.run(8);
    assert_eq!(ShareState::take_pause_lines(), ["BVAGENT SHARE resumed"]);
    assert_eq!(rig.guest.puts, ["a.txt"]);
}

#[test]
fn a_listing_too_large_in_bytes_pauses_too() {
    let mut rig = Rig::synced("too-large-bytes", "a.txt", b"one");
    let _ = ShareState::take_pause_lines();
    // Fewer entries than the limit, but names long enough to take the listing past its bytes.
    let name = "n".repeat(share_sync::MAX_LISTING_BYTES / 2000);
    rig.guest.bulk = (0..2001).map(|i| format!("{name}{i}|0|1|m0\n")).collect();
    rig.run(3);
    assert_eq!(ShareState::take_pause_lines(), paused("too-many-bytes", share_sync::MAX_LISTING_BYTES));
    std::fs::write(rig.dir.join("a.txt"), b"mac edit").unwrap();
    rig.run(8);
    assert_eq!(rig.guest.content("a.txt"), Some(&b"one"[..]));
}

#[test]
fn a_windows_folder_that_went_away_holds_the_share_instead_of_emptying_the_mac_folder() {
    // Renamed in Explorer after files synced, its listing failed, then a Mac edit: its PUT made the
    // folder again (the agent creates a file's parents), and the next listing, with only that file,
    // deleted every other file on the Mac.
    let mut rig = Rig::synced("folder-gone", "a.txt", b"one");
    std::fs::write(rig.dir.join("b.txt"), b"two").unwrap();
    rig.run(8);
    assert_eq!(rig.guest.content("b.txt"), Some(&b"two"[..]));
    let _ = ShareState::take_pause_lines();
    let renamed = std::mem::take(&mut rig.guest.files);
    rig.guest.root_missing = true;
    rig.run(4);
    std::fs::write(rig.dir.join("a.txt"), b"mac edit").unwrap();
    rig.run(12);
    assert_eq!(rig.host("b.txt").as_deref(), Some(&b"two"[..]), "the other Mac files stay");
    assert!(rig.guest.root_missing, "nothing made the Windows folder again");
    assert_eq!(ShareState::take_pause_lines(), ["BVAGENT SHARE paused windows-folder-unreadable C:\\share"]);
    // Renamed back: the share goes on and the Mac edit is sent.
    rig.guest.files = renamed;
    rig.guest.root_missing = false;
    rig.run(12);
    assert_eq!(ShareState::take_pause_lines(), ["BVAGENT SHARE resumed"]);
    assert_eq!(rig.guest.content("a.txt"), Some(&b"mac edit"[..]));
    assert_eq!(rig.host("b.txt").as_deref(), Some(&b"two"[..]));
}

#[test]
fn a_new_folder_in_place_of_the_missing_one_does_not_empty_the_mac_folder() {
    // Renamed in Explorer, sync paused, then a new folder of that name made: its listing named
    // none of the files, and all of them were deleted on the Mac.
    let mut rig = Rig::synced("folder-replaced", "a.txt", b"one");
    rig.guest.files.clear();
    rig.guest.root_missing = true;
    rig.run(4);
    rig.guest.root_missing = false;
    rig.guest.write("new.txt", b"made in Windows");
    rig.run(16);
    assert_eq!(rig.host("a.txt").as_deref(), Some(&b"one"[..]), "deleted on the Mac");
    assert_eq!(rig.guest.content("a.txt"), Some(&b"one"[..]), "the new folder gets the Mac's files");
    assert_eq!(rig.host("new.txt").as_deref(), Some(&b"made in Windows"[..]));
    // From then on a deletion in Windows is one again.
    let i = rig.guest.find("a.txt").unwrap();
    rig.guest.files.remove(i);
    rig.run(8);
    assert_eq!(rig.host("a.txt"), None);
}

#[test]
fn a_folder_replaced_while_the_agent_restarts_does_not_empty_the_mac_folder() {
    // A sign-out or a Guest Tools update: the new agent never saw the folder that went.
    let mut rig = Rig::synced("folder-replaced-restart", "a.txt", b"one");
    rig.guest.files.clear();
    rig.h.handle_service_reply("READY GUEST v3-share2 putdata bigfile putmtime", None, None, rig.now);
    assert!(matches!(rig.h.queue.iter().find(|req| is_share_req(req)), Some(ServiceReq::ShareLs)), "a listing goes first");
    rig.run(24);
    assert_eq!(rig.host("a.txt").as_deref(), Some(&b"one"[..]), "deleted on the Mac");
    assert_eq!(rig.guest.content("a.txt"), Some(&b"one"[..]));
}

#[test]
fn a_backup_put_in_place_of_the_missing_folder_does_not_replace_the_mac_files() {
    let mut rig = Rig::synced("folder-backup", "a.txt", b"current");
    std::fs::write(rig.dir.join("same.txt"), b"same").unwrap();
    rig.run(8);
    rig.guest.root_missing = true;
    rig.run(4);
    rig.guest.root_missing = false;
    rig.guest.write("a.txt", b"last year's");
    rig.guest.stamps.insert("A.TXT".into(), 1_700_000_000_000);
    // The same contents under another time are no other version.
    rig.guest.write("same.txt", b"same");
    rig.guest.stamps.insert("SAME.TXT".into(), 1_700_000_000_000);
    rig.run(24);
    assert_eq!(rig.host("a.txt").as_deref(), Some(&b"current"[..]), "the backup replaced the Mac file");
    assert_eq!(rig.guest.content("a.txt"), Some(&b"current"[..]));
    assert_eq!(rig.host("a (Windows copy).txt").as_deref(), Some(&b"last year's"[..]));
    assert_eq!(rig.host_names(), ["a (Windows copy).txt", "a.txt", "same.txt"]);
    rig.assert_settled();
}

#[test]
fn a_file_deleted_in_windows_goes_to_the_trash() {
    let mut rig = Rig::synced("trashed", "a.txt", b"one");
    let trash = rig.dir.with_extension("trash");
    std::fs::create_dir_all(&trash).unwrap();
    crate::agent_console::host_pasteboard::trash::TEST_TRASH.with(|dir| *dir.borrow_mut() = Some(trash.clone()));
    // What Office and other apps make and delete all the time is not worth keeping.
    std::fs::write(rig.dir.join("~$report.docx"), b"lock").unwrap();
    std::fs::write(rig.dir.join("A1B2.TMP"), b"temporary").unwrap();
    rig.run(8);
    rig.guest.files.clear();
    rig.run(8);
    assert_eq!(rig.host_names(), [] as [String; 0]);
    assert_eq!(std::fs::read(trash.join("a.txt")).unwrap(), b"one");
    assert_eq!(std::fs::read_dir(&trash).unwrap().count(), 1);
    std::fs::remove_dir_all(&trash).unwrap();
}

#[test]
fn a_windows_save_just_before_an_agent_restart_reaches_the_mac_under_its_name() {
    let mut rig = Rig::synced("save-then-restart", "a.txt", b"one");
    rig.guest.write("a.txt", b"saved, then signed out");
    rig.guest.stamps.insert("A.TXT".into(), file_mtime_ms(&rig.dir.join("a.txt")).unwrap() + 60_000);
    rig.h.handle_service_reply("READY GUEST v3-share2 putdata putmtime", None, None, rig.now);
    rig.run(16);
    assert_eq!(rig.host("a.txt").as_deref(), Some(&b"saved, then signed out"[..]));
    assert_eq!(rig.host_names(), ["a.txt"]);
    assert_eq!(rig.guest.content("a.txt"), Some(&b"saved, then signed out"[..]));
    rig.assert_settled();
}

#[test]
fn nothing_planned_from_a_listing_before_an_agent_restart_runs_after_it() {
    let mut rig = Rig::synced("planned-then-restart", "a.txt", b"one");
    let share = rig.h.share.as_mut().unwrap();
    share.fetch_mac.insert("a.txt".into(), None);
    share.host_actions.push_back(SyncAction::DeleteGuest { name: "c.txt".into() });
    let del = |name: &str, direction| ServiceReq::ShareDel { name: name.into(), direction };
    rig.h.queue.push_back(ServiceReq::ShareGet { name: "a.txt".into() });
    rig.h.queue.push_back(del("a.txt", ShareDelDirection::GuestToHost));
    rig.h.queue.push_back(del("b.txt", ShareDelDirection::HostToGuest));
    rig.h.handle_service_reply("READY GUEST v3-share2 putdata bigfile putmtime", None, None, rig.now);
    let left: Vec<_> = rig.h.queue.iter().filter(|req| is_share_req(req)).collect();
    assert!(matches!(left[..], [ServiceReq::ShareLs]), "{} requests", left.len());
    let share = rig.h.share.as_ref().unwrap();
    assert!(share.fetch_mac.is_empty() && share.host_actions.is_empty());
}

#[test]
fn a_deletion_done_on_the_mac_lets_the_next_one_follow_at_once() {
    // It sends Windows nothing, so no reply wakes the service: each of thousands waited for its tick.
    let mut rig = Rig::synced("deletes-follow", "a.txt", b"one");
    for name in ["b.txt", "c.txt"] {
        rig.h.queue.push_back(ServiceReq::ShareDel { name: name.into(), direction: ShareDelDirection::GuestToHost });
    }
    let waited = |rig: &mut Rig| {
        rig.h.service_pump_with_sender(rig.now, &mut |_| panic!("sent to Windows"));
        let since = Instant::now();
        std::thread::park_timeout(Duration::from_secs(2));
        since.elapsed()
    };
    assert!(waited(&mut rig) < Duration::from_secs(1), "the second deletion waits for the tick");
    assert!(waited(&mut rig) >= Duration::from_secs(1), "nothing is left to do");
}
