//! Root notices follow complete accepted host scans, not one identity match.

use super::*;

const BLOCKED: &str = "BVAGENT SHARE root-state blocked";
const READY: &str = "BVAGENT SHARE root-state ready";

fn missing_root_share(rig: &mut Rig) {
    std::fs::remove_dir(&rig.dir).unwrap();
    let _ = ShareState::take_root_notices();
    rig.h.share = Some(ShareState::new(
        ShareSync::new(512),
        rig.dir.clone(),
        ROOT.into(),
        Duration::from_millis(500),
    ));
    assert_eq!(ShareState::take_root_notices(), [BLOCKED], "before any scan");
}

#[test]
fn an_initially_missing_root_reports_once_and_recovers_after_an_accepted_scan() {
    let mut rig = Rig::new("root-notice-missing");
    missing_root_share(&mut rig);
    rig.run(12);
    assert!(ShareState::take_root_notices().is_empty());
    std::fs::create_dir(&rig.dir).unwrap();
    std::fs::write(rig.dir.join("a.txt"), b"after").unwrap();
    rig.run(12);
    assert_eq!(ShareState::take_root_notices(), [READY]);
    assert_eq!(rig.guest.content("a.txt"), Some(&b"after"[..]));
    rig.assert_settled();
    assert!(ShareState::take_root_notices().is_empty());
}

/// The drive plugged in while Windows still boots: the first scan already finds the folder.
#[test]
fn a_root_missing_at_the_start_and_back_before_the_first_scan_reports_ready() {
    let mut rig = Rig::new("root-notice-early");
    missing_root_share(&mut rig);
    std::fs::create_dir(&rig.dir).unwrap();
    std::fs::write(rig.dir.join("a.txt"), b"early").unwrap();
    rig.run(12);
    assert_eq!(ShareState::take_root_notices(), [READY]);
    assert_eq!(rig.guest.content("a.txt"), Some(&b"early"[..]));
    rig.assert_settled();
}

/// The folder came back between the app's check at Start (its missing-folder notice) and the
/// runtime's start: the runtime says `ready` at once, with no scan and no earlier `blocked`.
#[test]
fn a_root_present_when_the_runtime_starts_reports_ready_at_once() {
    let rig = Rig::new("root-notice-present");
    let _ = ShareState::take_root_notices();
    let _share = ShareState::new(ShareSync::new(512), rig.dir.clone(), ROOT.into(), Duration::from_millis(500));
    assert_eq!(ShareState::take_root_notices(), [READY]);
}

#[test]
fn a_restored_root_or_delivered_delete_alone_keeps_the_notice_until_a_scan() {
    let mut rig = Rig::synced("root-notice-queued-delete", "a.txt", b"A");
    assert_eq!(ShareState::take_root_notices(), [READY], "the runtime's first word on a present root");
    std::fs::remove_file(rig.dir.join("a.txt")).unwrap();
    assert!(rig.h.enqueue_one_share_host_change(rig.now));
    let holder = OwnedHolder::new("notice-queued-delete");
    let original = holder.replace_root(&rig);
    for _ in 0..3 {
        assert!(pump(&mut rig).is_empty());
    }
    assert!(matches!(rig.h.queue.front(), Some(ServiceReq::ShareDel {
        name, direction: ShareDelDirection::HostToGuest
    }) if name == "a.txt"));
    assert_eq!(ShareState::take_root_notices(), [BLOCKED]);
    restore_root(&rig, &original);
    let sent = pump(&mut rig);
    assert_eq!(sent.len(), 1, "{sent:?}");
    assert!(ShareState::take_root_notices().is_empty());
    for reply in rig.guest.reply(&sent[0]) {
        rig.h.handle_service_reply(&reply, None, None, rig.now);
    }
    assert!(rig.guest.content("a.txt").is_none());
    assert!(ShareState::take_root_notices().is_empty());
    rig.run(12);
    assert_eq!(ShareState::take_root_notices(), [READY]);
    rig.assert_settled();
    assert!(ShareState::take_root_notices().is_empty());
}

const EARLIER_MS: u128 = 1_794_096_000_000;

fn guest_save(rig: &mut Rig, name: &str, bytes: &[u8], ms: u128) {
    rig.guest.write(name, bytes);
    rig.guest.stamps.insert(name.to_uppercase(), ms);
}

fn mac_save(dir: &Path, name: &str, bytes: &[u8], ms: u128) {
    std::fs::write(dir.join(name), bytes).unwrap();
    set_mtime(&dir.join(name), (ms / 1000) as u64);
}

/// `bytes` are on both sides, under `name` or as its "(Windows copy)".
fn assert_kept(rig: &Rig, name: &str, bytes: &[u8], case: &str) {
    let copy = name.replace(".txt", " (Windows copy).txt");
    let on_mac = [name, &copy].iter().any(|name| rig.host(name).as_deref() == Some(bytes));
    let in_windows = [name, &copy].iter().any(|name| rig.guest.content(name) == Some(bytes));
    assert!(on_mac && in_windows, "{case}: {name} lost {:?}", String::from_utf8_lossy(bytes));
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Start {
    /// The VM was shut down and started again.
    Vm,
    /// Windows restarted within the run: a new session after an unclean end.
    Windows,
    /// As `Vm`, then the agent says READY again before the drive is back.
    Agent,
    /// No saved sync state.
    NoState,
}

/// The drive is plugged in `ticks` after a start without it.
fn drive_plugged_in_after(start: Start, ticks: usize) {
    let case = format!("{start:?} after {ticks}");
    let mut rig = Rig::new(&format!("root-late-{start:?}-{ticks}"));
    let vars = super::super::adopt_tests::vars(&rig);
    let state = (start != Start::NoState).then_some(vars.as_path());
    super::super::adopt_tests::new_session(&mut rig, state);
    for name in ["windows.txt", "mac.txt", "both.txt", "same.txt", "gone.txt"] {
        mac_save(&rig.dir, name, b"synced", EARLIER_MS);
    }
    rig.run(40);
    assert_eq!(rig.guest.files.len(), 5);
    let holder = OwnedHolder::new("late");
    let drive = holder.0.join("drive");
    std::fs::rename(&rig.dir, &drive).unwrap();
    if start == Start::Windows {
        rig.h.share = None;
    }
    let _ = ShareState::take_root_notices();
    super::super::adopt_tests::new_session(&mut rig, state);
    assert_eq!(ShareState::take_root_notices(), [BLOCKED]);
    guest_save(&mut rig, "windows.txt", b"Windows edit", EARLIER_MS + 60_000);
    guest_save(&mut rig, "both.txt", b"Windows side", EARLIER_MS + 60_000);
    guest_save(&mut rig, "new-both.txt", b"new in Windows", EARLIER_MS + 60_000);
    guest_save(&mut rig, "new-windows.txt", b"only Windows", EARLIER_MS + 60_000);
    mac_save(&drive, "mac.txt", b"Mac edit", EARLIER_MS + 90_000);
    mac_save(&drive, "both.txt", b"Mac side", EARLIER_MS + 90_000);
    mac_save(&drive, "new-both.txt", b"new on the Mac", EARLIER_MS + 90_000);
    mac_save(&drive, "new-mac.txt", b"only Mac", EARLIER_MS + 90_000);
    std::fs::remove_file(drive.join("gone.txt")).unwrap();
    let gets = rig.guest.gets.len();
    rig.run(ticks);
    if start == Start::Agent {
        rig.h.resync_after_agent_restart("host", rig.now);
        rig.run(1);
    }
    let fetched = rig.guest.gets.len() - gets;
    assert!(ShareState::take_root_notices().is_empty(), "{case}");
    replug(&rig, &drive);
    rig.run(80);
    assert_eq!(ShareState::take_root_notices(), [READY], "{case}");
    for (name, bytes) in [
        ("windows.txt", "Windows edit"),
        ("mac.txt", "Mac edit"),
        ("both.txt", "Windows side"),
        ("both.txt", "Mac side"),
        ("same.txt", "synced"),
        ("gone.txt", "synced"),
        ("new-both.txt", "new in Windows"),
        ("new-both.txt", "new on the Mac"),
        ("new-windows.txt", "only Windows"),
        ("new-mac.txt", "only Mac"),
    ] {
        assert_kept(&rig, name, bytes.as_bytes(), &case);
    }
    assert_eq!(fetched, 0, "{case}: fetched with no Mac folder to write to");
    assert!(!rig.host_names().iter().any(|name| name.starts_with("same (")), "{case}: {:?}", rig.host_names());
    if matches!(start, Start::Vm | Start::Agent) {
        // As with the folder there from the start: one side's edit replaces the other's old copy.
        assert_eq!(rig.host("windows.txt").as_deref(), Some(&b"Windows edit"[..]), "{case}");
        assert_eq!(rig.guest.content("mac.txt"), Some(&b"Mac edit"[..]), "{case}");
        assert_eq!(rig.host_names().len(), 10, "{case}: {:?}", rig.host_names());
    }
    rig.assert_settled();
}

#[test]
fn a_drive_plugged_in_after_a_vm_start_keeps_both_sides_edits() {
    // Each step of a poll: before the first listing, and at different points after it.
    for ticks in 0..6 {
        drive_plugged_in_after(Start::Vm, ticks);
    }
}

#[test]
fn a_drive_plugged_in_after_a_windows_restart_keeps_both_sides_edits() {
    for ticks in 0..6 {
        drive_plugged_in_after(Start::Windows, ticks);
        // The service has scanned once before an agent can say READY again.
        drive_plugged_in_after(Start::Agent, ticks + 1);
    }
}

#[test]
fn a_drive_plugged_in_late_without_saved_state_keeps_both_sides_edits() {
    for ticks in 0..6 {
        drive_plugged_in_after(Start::NoState, ticks);
    }
}

/// The drive goes before the first sync is over: what never synced has no version to compare.
#[test]
fn a_file_not_synced_before_an_unplug_keeps_its_windows_edit() {
    let mut rig = Rig::new("root-unsynced-unplug");
    for name in ["a.txt", "b.txt"] {
        mac_save(&rig.dir, name, b"Mac", EARLIER_MS);
        guest_save(&mut rig, name, b"Windows", EARLIER_MS - 60_000);
    }
    // The scan and the first listing, but no copy yet.
    rig.run(1);
    assert!(rig.guest.puts.is_empty() && !rig.h.share.as_ref().unwrap().engine.has_synced());
    let holder = OwnedHolder::new("unsynced");
    let drive = unplug(&mut rig, &holder);
    guest_save(&mut rig, "a.txt", b"Windows edit", EARLIER_MS + 60_000);
    guest_save(&mut rig, "new.txt", b"new in Windows", EARLIER_MS + 60_000);
    mac_save(&drive, "new.txt", b"new on the Mac", EARLIER_MS + 90_000);
    rig.run(6);
    replug(&rig, &drive);
    rig.run(40);
    for (name, bytes) in [("a.txt", "Windows edit"), ("a.txt", "Mac"), ("new.txt", "new in Windows"), ("new.txt", "new on the Mac")] {
        assert_kept(&rig, name, bytes.as_bytes(), "unsynced");
    }
    rig.assert_settled();
}

/// The drive lost its last write when it was pulled, and Windows restarted before it came back.
#[test]
fn an_older_file_on_a_late_drive_does_not_replace_the_synced_windows_copy() {
    for ticks in 0..6 {
        rolled_back_drive_plugged_in_after(ticks);
    }
}

fn rolled_back_drive_plugged_in_after(ticks: usize) {
    let mut rig = Rig::new(&format!("root-late-rolled-back-{ticks}"));
    let vars = super::super::adopt_tests::vars(&rig);
    super::super::adopt_tests::new_session(&mut rig, Some(&vars));
    guest_save(&mut rig, "a.txt", b"synced from Windows", EARLIER_MS);
    rig.run(40);
    assert_eq!(rig.host("a.txt").as_deref(), Some(&b"synced from Windows"[..]));
    let holder = OwnedHolder::new("late-rolled-back");
    let drive = holder.0.join("drive");
    std::fs::rename(&rig.dir, &drive).unwrap();
    super::super::adopt_tests::new_session(&mut rig, Some(&vars));
    rig.run(ticks);
    mac_save(&drive, "a.txt", b"before", EARLIER_MS - 60_000);
    replug(&rig, &drive);
    rig.run(40);
    assert_kept(&rig, "a.txt", b"synced from Windows", &format!("rolled back, after {ticks}"));
    assert_kept(&rig, "a.txt", b"before", &format!("rolled back, after {ticks}"));
    rig.assert_settled();
}

/// Only a listing compared with the Mac's files clears an earlier unclean stop.
#[test]
fn a_run_without_the_drive_does_not_clear_an_unclean_stop() {
    let mut rig = Rig::new("root-never-back");
    let vars = super::super::adopt_tests::vars(&rig);
    std::fs::remove_dir(&rig.dir).unwrap();
    super::super::adopt_tests::new_session(&mut rig, Some(&vars));
    guest_save(&mut rig, "a.txt", b"Windows", EARLIER_MS);
    rig.run(8);
    super::super::adopt_tests::new_session(&mut rig, Some(&vars));
    assert!(rig.h.share.as_ref().unwrap().sync_file.as_ref().unwrap().previous_unclean);
}
