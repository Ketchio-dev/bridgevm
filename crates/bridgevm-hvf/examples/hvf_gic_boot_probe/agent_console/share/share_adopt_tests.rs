//! A new session (a VM start or guest restart) sends nothing for files both
//! sides already hold, and still sends or fetches what changed while the VM
//! was off.

use super::*;
#[path = "share_settle_reproduction_tests.rs"]
mod settle_reproductions;
#[path = "share_unclean_tests.rs"]
mod unclean;

#[test]
fn a_new_session_sends_only_what_changed_while_the_vm_was_off() {
    assert_eq!(dotnet_time(1_794_096_312_123), "2026-11-08T00:05:12.1230000Z");
    let mut rig = Rig::new("new-session");
    let chunked = vec![5u8; SHARE_PUT_CHUNK_BYTES + 3];
    for (name, bytes) in [("a.txt", &b"alpha"[..]), ("same-size.txt", b"12345"), ("big.bin", &chunked)] {
        std::fs::write(rig.dir.join(name), bytes).unwrap();
    }
    rig.run(16);
    assert_eq!(rig.guest.puts.len(), 3, "{:?}", rig.guest.puts);

    // With the VM off a Mac file changes at its size, and the guest gained a file.
    let changed = rig.dir.join("same-size.txt");
    let later = std::fs::metadata(&changed).unwrap().modified().unwrap() + Duration::from_secs(2);
    std::fs::write(&changed, b"54321").unwrap();
    std::fs::File::options().write(true).open(&changed).unwrap().set_modified(later).unwrap();
    rig.guest.write("guest-only.txt", b"g");
    rig.h.share = Some(ShareState::new(ShareSync::new(512), rig.dir.clone(), ROOT.into(), Duration::from_millis(500)));
    let sent = rig.guest.puts.len();
    rig.run(16);
    assert_eq!(rig.guest.puts[sent..], ["same-size.txt"]);
    assert_eq!(rig.guest.content("same-size.txt"), Some(&b"54321"[..]));
    assert_eq!(rig.guest.gets, ["guest-only.txt"]);
    assert_eq!(rig.host("guest-only.txt").as_deref(), Some(&b"g"[..]));
    rig.assert_settled();

    // A file recorded this way syncs as before: a Mac edit is sent.
    std::fs::write(rig.dir.join("a.txt"), b"alpha 2").unwrap();
    rig.run(8);
    assert_eq!(rig.guest.content("a.txt"), Some(&b"alpha 2"[..]));
}

#[test]
fn a_failed_first_listing_holds_the_mac_files_until_a_listing_is_applied() {
    // A folder the guest cannot list may hold newer Windows copies: nothing goes over them.
    let mut rig = Rig::new("first-listing-fails");
    rig.guest.ls_error = true;
    std::fs::write(rig.dir.join("a.txt"), b"alpha").unwrap();
    rig.run(8);
    assert!(rig.guest.puts.is_empty(), "{:?}", rig.guest.puts);
    rig.guest.ls_error = false;
    rig.run(8);
    assert_eq!(rig.guest.puts, ["a.txt"]);
}

#[test]
fn a_mac_file_deleted_while_it_waits_for_the_first_listing_releases_its_guest_copy() {
    let mut rig = Rig::new("left-while-waiting");
    rig.guest.write("left.txt", b"guest copy");
    std::fs::write(rig.dir.join("left.txt"), b"mac copy, never sent").unwrap();
    // One tick: the host scan holds the file back, the first listing sees the guest copy held.
    rig.run(1);
    assert!(rig.guest.puts.is_empty() && rig.guest.gets.is_empty());
    std::fs::remove_file(rig.dir.join("left.txt")).unwrap();
    rig.run(8);
    assert_eq!(rig.guest.gets, ["left.txt"], "the guest copy stayed held");
    assert_eq!(rig.host("left.txt").as_deref(), Some(&b"guest copy"[..]));
    // And it syncs from then on: a guest edit reaches the Mac.
    rig.guest.write("left.txt", b"guest edit");
    rig.run(8);
    assert_eq!(rig.host("left.txt").as_deref(), Some(&b"guest edit"[..]));
}

#[test]
fn a_mac_file_deleted_and_restored_with_its_time_is_sent_again_not_adopted() {
    let mut rig = Rig::new("restored");
    let path = rig.dir.join("kept.txt");
    std::fs::write(&path, b"precious").unwrap();
    rig.run(8);
    assert_eq!(rig.guest.content("kept.txt"), Some(&b"precious"[..]));
    let mtime = std::fs::metadata(&path).unwrap().modified().unwrap();
    // Moved out of the share: the guest copy is deleted.
    std::fs::rename(&path, rig.dir.with_extension("aside")).unwrap();
    for _ in 0..8 {
        rig.run(1);
        if rig.guest.content("kept.txt").is_none() {
            break;
        }
    }
    assert_eq!(rig.guest.content("kept.txt"), None);
    // Moved back with its time before the next listing.
    std::fs::rename(rig.dir.with_extension("aside"), &path).unwrap();
    std::fs::File::options().write(true).open(&path).unwrap().set_modified(mtime).unwrap();
    rig.run(12);
    assert_eq!(rig.host("kept.txt").as_deref(), Some(&b"precious"[..]), "the restored Mac file was deleted");
    assert_eq!(rig.guest.content("kept.txt"), Some(&b"precious"[..]));
}

#[test]
fn only_the_first_listing_is_adopted_from_and_never_a_copy_deleted_since() {
    let time = "2026-11-08T00:05:12.1230000Z";
    let listed = || LsEntry { name: "x.txt".into(), size: 3, is_dir: false, mtime: time.into() };
    let session = || {
        let mut engine = ShareSync::new(1024);
        let host = HostFile { name: "x.txt".into(), size: 3, mtime_ms: 1_794_096_312_123 };
        assert_eq!(engine.on_host_scan_normalized([host]).len(), 1);
        // The waiting Mac file holds the listed copy: nothing to fetch.
        assert!(engine.on_guest_listing_normalized([listed()]).is_empty());
        engine
    };
    let mut first = session();
    assert!(first.adopt_listed_copy("x.txt", b"abc", 1_794_096_312_123));
    // Deleted in the guest by the host's DEL, then the Mac file comes back: send it, never adopt it.
    first.on_guest_deleted("x.txt");
    assert!(!first.adopt_listed_copy("x.txt", b"abc", 1_794_096_312_123));
    let mut later = session();
    assert!(later.on_guest_listing_normalized([listed()]).is_empty());
    assert!(!later.adopt_listed_copy("x.txt", b"abc", 1_794_096_312_123), "adopted from a second listing");
}

#[test]
fn a_name_the_host_tried_to_send_is_never_adopted_from_the_listing() {
    let mut engine = ShareSync::new(1024);
    let host = |size, mtime_ms| HostFile { name: "x.txt".into(), size, mtime_ms };
    assert_eq!(engine.on_host_scan_normalized([host(4, 1_794_096_400_000)]).len(), 1);
    let listed = LsEntry { name: "x.txt".into(), size: 3, is_dir: false, mtime: "2026-11-08T00:05:12.1230000Z".into() };
    assert!(engine.on_guest_listing_normalized([listed]).is_empty());
    // The Mac file differs: the host sends it, and the PUT fails after the guest truncated its copy.
    assert!(!engine.adopt_listed_copy("x.txt", b"abcd", 1_794_096_400_000));
    assert!(engine.on_host_file("x.txt".into(), b"abcd".to_vec(), 1_794_096_400_000).is_some());
    engine.on_put_rejected("x.txt", std::time::Instant::now());
    // Restored to the listed size and time (cp -p): the guest copy is not the listed one any more.
    assert_eq!(engine.on_host_scan_normalized([host(3, 1_794_096_312_123)]).len(), 1);
    assert!(!engine.adopt_listed_copy("x.txt", b"abc", 1_794_096_312_123), "adopted a copy the PUT may have cut short");
}

fn now_ms() -> u128 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis()
}

const HOUR_MS: u128 = 3_600_000;

/// The VM's UEFI vars beside the share folder (never inside it); its synced state goes next to it.
pub(super) fn vars(rig: &Rig) -> PathBuf {
    let vars = rig.dir.with_extension("vars.fd");
    for suffix in ["", ".share-sync", ".share-sync-puts"] {
        let mut path = vars.as_os_str().to_owned();
        path.push(suffix);
        let _ = std::fs::remove_file(path);
    }
    vars
}

/// A new session (a VM start or guest restart), with the state at `vars` when given.
pub(super) fn new_session(rig: &mut Rig, vars: Option<&Path>) {
    let one_way = rig.h.share.as_ref().is_some_and(|share| share.engine.to_windows_only());
    // Existing adoption tests model a normal shutdown unless they explicitly drop the share.
    if let Some(share) = rig.h.share.as_mut() {
        if let Some(file) = share.sync_file.as_mut() { file.finish_clean(&mut share.engine); }
    }
    rig.h.share = None; // the old session ends first and leaves its state on disk
    let engine = if one_way { ShareSync::to_windows(512, false) } else { ShareSync::new(512) };
    let mut share = ShareState::new(engine, rig.dir.clone(), ROOT.into(), Duration::from_millis(500));
    if let Some(vars) = vars {
        share.attach_sync_state(vars);
    }
    rig.h.share = Some(share);
}

#[test]
fn copying_to_windows_keeps_the_name_of_a_guest_edit_until_the_mac_changes() {
    let mut rig = Rig::new("copy-windows-restart");
    rig.h.share.as_mut().unwrap().engine = ShareSync::to_windows(512, false).into();
    let vars = vars(&rig);
    new_session(&mut rig, Some(&vars));
    std::fs::write(rig.dir.join("doc.bin"), b"Mac source").unwrap();
    std::fs::write(rig.dir.join("other.txt"), b"old Mac").unwrap();
    rig.run(8);
    assert_eq!(rig.guest.content("doc.bin"), Some(&b"Mac source"[..]));
    assert_eq!(rig.guest.content("other.txt"), Some(&b"old Mac"[..]));
    settle(&mut rig);
    rig.guest.write("doc.bin", b"work in progress");
    std::fs::write(rig.dir.join("other.txt"), b"newer Mac").unwrap();
    new_session(&mut rig, Some(&vars));
    rig.run(20);
    assert_eq!(rig.guest.content("doc.bin"), Some(&b"work in progress"[..]));
    assert_eq!(rig.guest.content("other.txt"), Some(&b"newer Mac"[..]));
    assert_eq!(rig.guest.content("other (Windows copy).txt"), None);
    std::fs::write(rig.dir.join("doc.bin"), b"Mac revision").unwrap();
    rig.run(10);
    assert_eq!(rig.guest.content("doc.bin"), Some(&b"Mac revision"[..]));
    assert_eq!(rig.guest.content("doc (Windows copy).bin"), Some(&b"work in progress"[..]));
    assert!(rig.guest.gets.is_empty());
    new_session(&mut rig, None);
    let _ = self::vars(&rig);
}

#[test]
fn copying_to_windows_resumes_an_edit_even_before_the_copy_mark_settles() {
    let mut rig = Rig::new("copy-windows-quick-resume");
    let vars = vars(&rig);
    rig.h.share.as_mut().unwrap().engine = ShareSync::to_windows(512, false).into();
    new_session(&mut rig, Some(&vars));
    std::fs::write(rig.dir.join("doc.bin"), b"Mac source").unwrap();
    rig.run(8);
    assert_eq!(rig.guest.content("doc.bin"), Some(&b"Mac source"[..]));
    rig.guest.write("doc.bin", b"work in progress");
    rig.h.share = None; // Suspend does not run SYSTEM_OFF.
    let mut share = ShareState::new(ShareSync::to_windows(512, true), rig.dir.clone(), ROOT.into(), Duration::from_millis(500));
    share.attach_sync_state(&vars);
    assert!(share.engine.marked("doc.bin"));
    rig.h.share = Some(share);
    rig.run(12);
    assert_eq!(rig.guest.content("doc.bin"), Some(&b"work in progress"[..]));
    assert_eq!(rig.guest.content("doc (Windows copy).bin"), None);
    new_session(&mut rig, None);
    let _ = self::vars(&rig);
}

/// A file Windows made at `guest_ms` (its clock), synced to the Mac with that time.
fn synced_from_guest(label: &str, guest_ms: u128, state: bool) -> (Rig, PathBuf) {
    let mut rig = Rig::new(label);
    let vars = vars(&rig);
    new_session(&mut rig, state.then_some(vars.as_path()));
    rig.guest.write("doc.bin", b"old version");
    rig.guest.stamps.insert("DOC.BIN".into(), guest_ms);
    rig.run(8);
    assert_eq!(rig.host("doc.bin").as_deref(), Some(&b"old version"[..]));
    (rig, vars)
}

#[test]
fn a_guest_edit_a_restart_cut_off_reaches_the_mac_instead_of_the_older_mac_copy_overwriting_it() {
    // Live (share-interrupt-20261109 s2): Windows replaced a synced file, the guest rebooted while
    // the new version was copied to the Mac, and the next session sent the older Mac copy over it.
    // No clock decides: the guest's runs hours behind or ahead (a time zone read as UTC).
    for skew in [-5 * HOUR_MS as i128, 5 * HOUR_MS as i128] {
        let guest_now = |offset: u128| (now_ms() as i128 + skew) as u128 + offset;
        let (mut rig, vars) = synced_from_guest("guest-edit", guest_now(0), true);
        settle(&mut rig);
        rig.guest.write("doc.bin", b"new version, longer");
        rig.guest.stamps.insert("DOC.BIN".into(), guest_now(60_000));
        new_session(&mut rig, Some(&vars));
        let sent = rig.guest.puts.len();
        rig.run(16);
        assert_eq!(rig.guest.content("doc.bin"), Some(&b"new version, longer"[..]), "skew {skew}: the older Mac copy overwrote the guest edit");
        assert_eq!(rig.guest.puts[sent..], [] as [String; 0]);
        assert_eq!(rig.host("doc.bin").as_deref(), Some(&b"new version, longer"[..]));
        rig.assert_settled();
    }
}

#[test]
fn a_mac_case_rename_does_not_lose_a_windows_edit_at_restart() {
    let (mut rig, vars) = synced_from_guest("mac-case-edit", now_ms() - HOUR_MS, true);
    settle(&mut rig);
    std::fs::rename(rig.dir.join("doc.bin"), rig.dir.join("Doc.bin")).unwrap();
    rig.run(8);
    assert_eq!(rig.host_names(), ["Doc.bin"]);
    rig.guest.write("doc.bin", b"Windows edit");
    rig.guest.stamps.insert("DOC.BIN".into(), now_ms());
    new_session(&mut rig, Some(&vars));
    rig.run(24);
    assert_eq!(rig.guest.content("doc.bin"), Some(&b"Windows edit"[..]));
    assert_eq!(rig.host("Doc.bin").as_deref(), Some(&b"Windows edit"[..]));
    assert_eq!(rig.host_names(), ["Doc.bin"]);
    rig.assert_settled();
}

#[test]
fn an_unconfirmed_put_under_a_third_spelling_cannot_replace_the_complete_mac_copy() {
    let stamp = now_ms() - HOUR_MS;
    let (mut rig, vars) = synced_from_guest("case-partial", stamp, true);
    settle(&mut rig);
    // History says doc.bin. An older agent opens DOC.bin, truncates it
    // and fails. Undo the Mac change under yet another spelling.
    let upper = rig.dir.join("DOC.bin");
    std::fs::rename(rig.dir.join("doc.bin"), &upper).unwrap();
    std::fs::write(&upper, b"Mac update").unwrap();
    rig.guest.old_agent = true;
    rig.guest.failing.insert("DOC.bin".into());
    rig.run(8);
    assert_eq!(rig.guest.content("doc.bin"), Some(&b"Mac u"[..]));
    rig.guest.stamps.insert("DOC.BIN".into(), now_ms());
    let restored = rig.dir.join("Doc.bin");
    std::fs::rename(upper, &restored).unwrap();
    std::fs::write(&restored, b"old version").unwrap();
    let time = std::time::UNIX_EPOCH + Duration::from_millis(stamp as u64);
    std::fs::File::options().write(true).open(&restored).unwrap().set_modified(time).unwrap();
    rig.guest.old_agent = false;
    rig.guest.failing.clear();
    new_session(&mut rig, Some(&vars));
    rig.run(24);
    assert_eq!(rig.host("Doc.bin").as_deref(), Some(&b"old version"[..]));
    assert_eq!(rig.guest.content("doc.bin"), Some(&b"old version"[..]));
    // The host cannot tell what is there from a Windows edit: it stays beside.
    assert_eq!(rig.host_names(), ["Doc.bin", "doc (Windows copy).bin"]);
    rig.assert_settled();
}

#[test]
fn a_guest_edit_a_restart_cut_off_under_a_case_renamed_name_is_not_overwritten() {
    // Explorer renamed doc.bin to Doc.bin (the Mac keeps its spelling), then a Windows edit was
    // cut off by a restart: the next session must still take the listed Doc.bin for doc.bin.
    let guest_now = |offset: u128| now_ms() - HOUR_MS + offset;
    let (mut rig, vars) = synced_from_guest("case-edit", guest_now(0), true);
    settle(&mut rig);
    rig.guest.files[0].0 = "Doc.bin".into();
    rig.run(8);
    assert_eq!(rig.host_names(), ["doc.bin"]);
    rig.guest.write("Doc.bin", b"new version, longer");
    rig.guest.stamps.insert("DOC.BIN".into(), guest_now(60_000));
    new_session(&mut rig, Some(&vars));
    let sent = rig.guest.puts.len();
    rig.run(16);
    assert_eq!(rig.guest.content("Doc.bin"), Some(&b"new version, longer"[..]), "the older Mac copy overwrote the Windows edit");
    assert_eq!(rig.guest.puts[sent..], [] as [String; 0]);
    assert_eq!(rig.host("doc.bin").as_deref(), Some(&b"new version, longer"[..]));
    assert_eq!(rig.host_names(), ["doc.bin"]);
    assert_eq!(rig.guest.files[0].0, "Doc.bin");
    rig.assert_settled();
}

#[test]
fn a_mac_edit_while_the_vm_was_off_is_sent_though_the_guest_clock_runs_ahead() {
    let (mut rig, vars) = synced_from_guest("mac-edit", now_ms() + 5 * HOUR_MS, true);
    std::fs::write(rig.dir.join("doc.bin"), b"edited on the Mac").unwrap();
    new_session(&mut rig, Some(&vars));
    rig.run(16);
    assert_eq!(rig.host("doc.bin").as_deref(), Some(&b"edited on the Mac"[..]));
    assert_eq!(rig.guest.content("doc.bin"), Some(&b"edited on the Mac"[..]));
    assert_eq!(rig.guest.gets.iter().filter(|name| *name == "doc.bin").count(), 1, "the older guest copy was fetched again");
}

#[test]
fn a_mac_timestamp_change_does_not_mask_a_later_windows_save() {
    let (mut rig, vars) = synced_from_guest("mac-touch", now_ms() - HOUR_MS, true);
    settle(&mut rig);
    std::fs::write(rig.dir.join("doc.bin"), b"old version").unwrap();
    rig.run(12);
    assert!(rig.guest.puts.is_empty());
    rig.guest.write("doc.bin", b"Windows edit");
    rig.guest.stamps.insert("DOC.BIN".into(), now_ms() + HOUR_MS);
    new_session(&mut rig, Some(&vars));
    rig.run(24);
    assert_eq!(rig.host("doc.bin").as_deref(), Some(&b"Windows edit"[..]));
    assert_eq!(rig.guest.content("doc.bin"), Some(&b"Windows edit"[..]));
    rig.assert_settled();
}

/// v0 then v1 made in Windows and synced. Return v0's time for a later rollback.
fn synced_v1(label: &str) -> (Rig, PathBuf, u128) {
    let v0 = now_ms() - 2 * HOUR_MS;
    let (mut rig, vars) = synced_from_guest(label, v0, true);
    rig.guest.write("doc.bin", b"version one");
    rig.guest.stamps.insert("DOC.BIN".into(), v0 + 60_000);
    rig.run(8);
    assert_eq!(rig.host("doc.bin").as_deref(), Some(&b"version one"[..]));
    settle(&mut rig);
    (rig, vars, v0)
}

fn reverted(label: &str) -> (Rig, PathBuf, u128) {
    let (mut rig, vars, v0) = synced_v1(label);
    rig.guest.write("doc.bin", b"old version");
    rig.guest.stamps.insert("DOC.BIN".into(), v0);
    (rig, vars, v0)
}

/// Restart with identical bytes but different clocks, then restart with Windows back at v0.
fn restart_then_rollback(mut rig: Rig, vars: &Path, v0: u128, expected_gets: &[&str]) {
    let inode = rig.inode("doc.bin");
    let gets = rig.guest.gets.len();
    new_session(&mut rig, Some(vars));
    rig.run(16);
    assert_eq!(&rig.guest.gets[gets..], expected_gets);
    assert_eq!(rig.inode("doc.bin"), inode, "the Mac file was rewritten");
    let restart_puts = rig.guest.puts.len();

    rig.guest.write("doc.bin", b"old version");
    rig.guest.stamps.insert("DOC.BIN".into(), v0);
    new_session(&mut rig, Some(vars));
    rig.run(16);
    assert_eq!(rig.host("doc.bin").as_deref(), Some(&b"version one"[..]), "v0 replaced v1 after {restart_puts} restart PUTs");
    assert_eq!(rig.guest.content("doc.bin"), Some(&b"version one"[..]));
    assert_eq!(restart_puts, 0, "sent the unchanged v1");
    assert_eq!(&rig.guest.gets[gets..], expected_gets, "fetched the rollback");
    assert_eq!(rig.guest.puts, ["doc.bin"], "only the rollback needs a PUT");
}

#[test]
fn a_mac_touch_clock_pair_survives_restart_and_windows_rollback() {
    let (mut rig, vars, v0) = synced_v1("clock-pair-mac");
    std::fs::write(rig.dir.join("doc.bin"), b"version one").unwrap();
    rig.run(12);
    restart_then_rollback(rig, &vars, v0, &[]);
}

#[test]
fn a_windows_touch_clock_pair_survives_restart_and_windows_rollback() {
    let (mut rig, vars, v0) = synced_v1("clock-pair-windows");
    rig.guest.stamps.insert("DOC.BIN".into(), v0 + 120_000);
    rig.run(12);
    restart_then_rollback(rig, &vars, v0, &[]);
}

#[test]
fn a_clock_pair_first_seen_by_a_same_content_get_at_restart_survives_windows_rollback() {
    let (mut rig, vars, v0) = synced_v1("clock-pair-get");
    rig.guest.stamps.insert("DOC.BIN".into(), v0 + 120_000);
    restart_then_rollback(rig, &vars, v0, &["doc.bin"]);
}

#[test]
fn a_clock_pair_does_not_hide_a_same_size_mac_edit_while_off() {
    let (mut rig, vars, v0) = synced_v1("clock-pair-edit");
    rig.guest.stamps.insert("DOC.BIN".into(), v0 + 120_000);
    rig.run(12);
    std::fs::write(rig.dir.join("doc.bin"), b"version two").unwrap();
    new_session(&mut rig, Some(&vars));
    rig.run(16);
    assert_eq!(rig.guest.content("doc.bin"), Some(&b"version two"[..]));
    assert_eq!(rig.guest.puts, ["doc.bin"]);
}

#[test]
fn a_timestamp_change_does_not_create_a_recovery_copy_after_an_unclean_stop() {
    for on_mac in [true, false] {
        let (mut rig, vars) = synced_from_guest("touch-unclean", now_ms() - HOUR_MS, true);
        settle(&mut rig);
        if on_mac {
            std::fs::write(rig.dir.join("doc.bin"), b"old version").unwrap();
        } else {
            rig.guest.stamps.insert("DOC.BIN".into(), now_ms());
        }
        rig.run(12);
        rig.h.share = None;
        new_session(&mut rig, Some(&vars));
        rig.run(24);
        assert_eq!(rig.host_names(), ["doc.bin"], "on_mac={on_mac}");
    }
}

#[test]
fn a_mac_timestamp_change_still_protects_against_windows_rollback() {
    let (mut rig, vars, v0) = reverted("touch-rollback");
    rig.guest.write("doc.bin", b"version one");
    rig.guest.stamps.insert("DOC.BIN".into(), v0 + 60_000);
    std::fs::write(rig.dir.join("doc.bin"), b"version one").unwrap();
    rig.run(12);
    rig.guest.write("doc.bin", b"old version");
    rig.guest.stamps.insert("DOC.BIN".into(), v0);
    new_session(&mut rig, Some(&vars));
    rig.run(24);
    assert_eq!(rig.host("doc.bin").as_deref(), Some(&b"version one"[..]));
    assert_eq!(rig.guest.content("doc.bin"), Some(&b"version one"[..]));
}

#[test]
fn a_guest_copy_back_at_the_previous_synced_version_gets_the_mac_copy_again() {
    let (mut rig, vars, _) = reverted("reverted");
    new_session(&mut rig, Some(&vars));
    let gets = rig.guest.gets.len();
    rig.run(16);
    assert_eq!(rig.guest.gets.len(), gets, "{:?}", rig.guest.gets);
    assert_eq!(rig.host("doc.bin").as_deref(), Some(&b"version one"[..]));
    assert_eq!(rig.guest.content("doc.bin"), Some(&b"version one"[..]));
}

#[test]
fn a_mac_case_rename_preserves_the_previous_version_rollback_check() {
    let (mut rig, vars, _) = reverted("case-reverted");
    std::fs::rename(rig.dir.join("doc.bin"), rig.dir.join("Doc.bin")).unwrap();
    new_session(&mut rig, Some(&vars));
    rig.run(16);
    assert_eq!(rig.host("Doc.bin").as_deref(), Some(&b"version one"[..]));
    assert_eq!(rig.guest.content("doc.bin"), Some(&b"version one"[..]));
    rig.assert_settled();
}

#[test]
fn a_put_cut_short_leaves_a_guest_copy_that_is_never_fetched() {
    // The Mac copy goes back to the reverted guest and is cut short: the guest truncated, wrote
    // part of it and stamped it with its own clock; then the session ends (a probe kill).
    let (mut rig, vars, _) = reverted("cut-short");
    rig.guest.old_agent = true;
    rig.guest.failing.insert("doc.bin".into());
    new_session(&mut rig, Some(&vars));
    rig.run(4);
    assert_eq!(rig.guest.content("doc.bin"), Some(&b"versi"[..]), "the PUT did not cut the copy short");
    rig.guest.stamps.insert("DOC.BIN".into(), now_ms() + 3 * HOUR_MS);
    rig.guest.failing.clear();
    new_session(&mut rig, Some(&vars));
    let gets = rig.guest.gets.len();
    rig.run(16);
    assert_eq!(rig.guest.gets.len(), gets, "the partial guest copy was fetched: {:?}", rig.guest.gets);
    assert_eq!(rig.host("doc.bin").as_deref(), Some(&b"version one"[..]));
    assert_eq!(rig.guest.content("doc.bin"), Some(&b"version one"[..]));
}

#[test]
fn a_missing_corrupt_foreign_or_unwritable_state_keeps_the_mac_winning_and_the_share_going() {
    for case in ["missing", "corrupt", "other-share", "unwritable"] {
        let (mut rig, vars) = synced_from_guest(&format!("state-{case}"), now_ms() - HOUR_MS, true);
        let mut versions = vars.as_os_str().to_owned();
        versions.push(".share-sync");
        rig.h.share = None;
        let vars = match case {
            "missing" => {
                std::fs::remove_file(&versions).unwrap();
                vars
            }
            "corrupt" => {
                std::fs::write(&versions, b"bridgevm-share-sync 1\nroot \nseq x\n").unwrap();
                vars
            }
            "other-share" => {
                let text = std::fs::read_to_string(&versions).unwrap();
                let mut other = String::new();
                base64_encode_into(b"/elsewhere", &mut other);
                let root = text.lines().nth(1).unwrap().to_string();
                std::fs::write(&versions, text.replace(&root, &format!("root {other}"))).unwrap();
                vars
            }
            _ => rig.dir.with_extension("no-such-dir").join("vars.fd"),
        };
        rig.guest.write("doc.bin", b"new version, longer");
        rig.guest.stamps.insert("DOC.BIN".into(), now_ms());
        new_session(&mut rig, Some(&vars));
        rig.run(16);
        // As without a state: the Mac copy wins, and the share keeps syncing.
        assert_eq!(rig.guest.content("doc.bin"), Some(&b"old version"[..]), "{case}");
        std::fs::write(rig.dir.join("after.txt"), b"still syncing").unwrap();
        rig.run(8);
        assert_eq!(rig.guest.content("after.txt"), Some(&b"still syncing"[..]), "{case}");
        if case == "unwritable" {
            let mut marks = vars.as_os_str().to_owned();
            marks.push(".share-sync-puts");
            assert!(!Path::new(&marks).exists());
        }
    }
}

/// Past SYNC_SETTLE: the last transfer's mark is gone (in memory and, at the session end, on disk).
fn settle(rig: &mut Rig) {
    rig.run(share_sync::share_synced::SYNC_SETTLE.as_secs() as usize + 4);
    assert!(!rig.h.share.as_ref().unwrap().engine.marked("doc.bin"), "the mark did not settle");
}

/// The guest copy cut short by a force-stop before it reached the guest's disk: part of it,
/// stamped with the guest's clock (hours ahead).
fn cut_short(rig: &mut Rig) {
    let whole = rig.guest.content("doc.bin").unwrap().to_vec();
    rig.guest.write("doc.bin", &whole[..whole.len() / 2]);
    rig.guest.stamps.insert("DOC.BIN".into(), now_ms() + 4 * HOUR_MS);
}

/// After a force-stop a marked name's differing guest copy may be cut short or a genuine edit
/// (#648): it never replaces the Mac copy, and is kept only beside it.
fn assert_kept_beside(rig: &Rig, mac: &[u8], cut: &[u8]) {
    assert_eq!(rig.host("doc.bin").as_deref(), Some(mac), "the cut-short guest copy replaced the Mac copy");
    assert_eq!(rig.guest.content("doc.bin"), Some(mac));
    assert_eq!(rig.host("doc (Windows copy).bin").as_deref(), Some(cut));
}

#[test]
fn a_put_the_guest_had_not_settled_when_the_session_ended_is_sent_again_and_its_guest_copy_kept_beside() {
    let mut rig = Rig::new("put-unsettled");
    let vars = vars(&rig);
    new_session(&mut rig, Some(&vars));
    std::fs::write(rig.dir.join("doc.bin"), b"the Mac's version").unwrap();
    rig.run(8);
    assert_eq!(rig.guest.content("doc.bin"), Some(&b"the Mac's version"[..]));
    // Confirmed, then a force-stop within SYNC_SETTLE: Windows had not written it all.
    cut_short(&mut rig);
    rig.h.share = None; // force-stop is NOT observed SYSTEM_OFF
    new_session(&mut rig, Some(&vars));
    rig.run(16);
    assert_kept_beside(&rig, b"the Mac's version", b"the Mac'");
}

#[test]
fn a_fetched_copy_the_guest_had_not_settled_when_the_session_ended_is_kept_only_beside() {
    let (mut rig, vars) = synced_from_guest("get-unsettled", now_ms() - HOUR_MS, true);
    cut_short(&mut rig);
    rig.h.share = None; // force-stop is NOT observed SYSTEM_OFF
    new_session(&mut rig, Some(&vars));
    rig.run(16);
    assert_kept_beside(&rig, b"old version", b"old v");
}

#[test]
fn a_guest_edit_after_the_last_transfer_settled_is_still_fetched() {
    let (mut rig, vars) = synced_from_guest("settled", now_ms() - HOUR_MS, true);
    settle(&mut rig);
    rig.guest.write("doc.bin", b"edited after it settled");
    rig.guest.stamps.insert("DOC.BIN".into(), now_ms() - HOUR_MS + 60_000);
    new_session(&mut rig, Some(&vars));
    rig.run(16);
    assert_eq!(rig.host("doc.bin").as_deref(), Some(&b"edited after it settled"[..]));
    assert_eq!(rig.guest.content("doc.bin"), Some(&b"edited after it settled"[..]));
}

#[test]
fn a_windows_copy_fetched_with_the_mac_files_own_bytes_leaves_the_mac_file_as_it_is() {
    // #651: a Windows copy with a new time but the same bytes (saved unchanged, say) is fetched,
    // yet the Mac file is not replaced, dated with Windows' time or quarantined.
    let mut rig = Rig::new("same-bytes");
    let vars = vars(&rig);
    new_session(&mut rig, Some(&vars));
    std::fs::write(rig.dir.join("doc.bin"), b"the Mac's version").unwrap();
    for _ in 0..24 {
        rig.run(1);
        if !rig.guest.puts.is_empty() {
            break;
        }
    }
    assert_eq!(rig.guest.content("doc.bin"), Some(&b"the Mac's version"[..]));
    settle(&mut rig);
    rig.guest.stamps.insert("DOC.BIN".into(), now_ms() - HOUR_MS);
    let mac = |rig: &Rig| (rig.inode("doc.bin"), std::fs::metadata(rig.dir.join("doc.bin")).unwrap().modified().unwrap());
    let quarantined = |rig: &Rig| {
        let path = std::ffi::CString::new(rig.dir.join("doc.bin").into_os_string().into_encoded_bytes()).unwrap();
        // SAFETY: NUL-terminated path and name; a size query, no buffer.
        let len = unsafe {
            libc::getxattr(path.as_ptr(), c"com.apple.quarantine".as_ptr(), std::ptr::null_mut(), 0, 0, libc::XATTR_NOFOLLOW)
        };
        len >= 0
    };
    let before = mac(&rig);
    new_session(&mut rig, Some(&vars));
    let gets = rig.guest.gets.len();
    rig.run(16);
    assert_eq!(rig.guest.gets[gets..], ["doc.bin"]);
    assert_eq!(mac(&rig), before, "the Mac file was rewritten");
    assert!(!quarantined(&rig), "the Mac file was quarantined");
    assert_eq!(rig.host_names(), ["doc.bin"], "a Windows copy was kept beside");
    assert_eq!(rig.guest.content("doc.bin"), Some(&b"the Mac's version"[..]));
    // The next session does not fetch it again, and the Mac file stays as it is.
    new_session(&mut rig, Some(&vars));
    let gets = rig.guest.gets.len();
    rig.run(16);
    assert_eq!(rig.guest.gets.len(), gets, "{:?}", rig.guest.gets);
    assert_eq!(mac(&rig), before, "the Mac file was rewritten in the third session");
    assert_eq!(rig.guest.content("doc.bin"), Some(&b"the Mac's version"[..]));
}

#[test]
fn one_scan_pass_of_several_puts_writes_the_marks_once() {
    let mut rig = Rig::new("mark-batch");
    let vars = vars(&rig);
    new_session(&mut rig, Some(&vars));
    rig.run(4);
    for k in 0..5 {
        std::fs::write(rig.dir.join(format!("f{k}.txt")), b"burst").unwrap();
    }
    rig.run(16);
    assert_eq!(rig.guest.puts.len(), 5, "{:?}", rig.guest.puts);
    let mut marks = vars.as_os_str().to_owned();
    marks.push(".share-sync-puts");
    let text = std::fs::read_to_string(marks).unwrap();
    assert_eq!(text.lines().nth(2), Some("seq 1"), "one mark write per PUT: {text}");
}

#[test]
fn a_snapshot_restore_drops_the_synced_state_so_the_rolled_back_guest_copy_is_not_fetched() {
    // snapshot_pair_cli restore rolls the guest disk and the vars back while the Mac folder stays
    // current; a state left beside the vars would take the guest's older copy for an edit.
    use bridgevm_hvf::snapshot_pair::{create_snapshot, restore_snapshot};
    let mut rig = Rig::new("snapshot-restore");
    let vm = rig.dir.with_extension("vm");
    let _ = std::fs::remove_dir_all(&vm);
    std::fs::create_dir(&vm).unwrap();
    let (disk, vars, snap) = (vm.join("disk.raw"), vm.join("vars.fd"), vm.join("snap"));
    std::fs::write(&disk, b"guest disk").unwrap();
    std::fs::write(&vars, b"uefi vars").unwrap();
    create_snapshot(&disk, &vars, &snap, "vm").unwrap();
    // Since the snapshot, two Windows versions synced to the Mac.
    new_session(&mut rig, Some(&vars));
    for (content, age) in [(&b"version two"[..], 2 * HOUR_MS), (b"version three, current", HOUR_MS)] {
        rig.guest.write("doc.bin", content);
        rig.guest.stamps.insert("DOC.BIN".into(), now_ms() - age);
        rig.run(8);
        assert_eq!(rig.host("doc.bin").as_deref(), Some(content));
        settle(&mut rig);
    }
    rig.h.share = None;
    restore_snapshot(&snap, &disk, &vars).unwrap();
    // The restored guest disk holds the copy from before: neither version the state lists.
    rig.guest.write("doc.bin", b"version one, in the snapshot");
    rig.guest.stamps.insert("DOC.BIN".into(), now_ms() - 3 * HOUR_MS);
    new_session(&mut rig, Some(&vars));
    let gets = rig.guest.gets.len();
    rig.run(16);
    assert_eq!(rig.guest.gets[gets..], [] as [String; 0], "the rolled-back guest copy was fetched");
    assert_eq!(rig.host("doc.bin").as_deref(), Some(&b"version three, current"[..]));
    assert_eq!(rig.guest.content("doc.bin"), Some(&b"version three, current"[..]));
    rig.h.share = None; // the session's state thread ends before its files go
    std::fs::remove_dir_all(&vm).unwrap();
}

#[test]
fn a_put_waits_until_the_state_thread_has_its_mark_on_disk() {
    let mut rig = Rig::new("mark-gate");
    let vars = vars(&rig);
    new_session(&mut rig, Some(&vars));
    rig.run(4);
    let marks = rig.h.share.as_ref().and_then(ShareState::sync_marks).unwrap();
    marks.hold.store(true, std::sync::atomic::Ordering::Release);
    std::fs::write(rig.dir.join("gated.txt"), b"after its mark").unwrap();
    rig.run(6);
    assert_eq!(rig.guest.puts, [] as [String; 0], "a PUT went out before its mark was on disk");
    assert!(rig.h.share.as_ref().unwrap().held_put.is_some());
    marks.hold.store(false, std::sync::atomic::Ordering::Release);
    rig.run(4);
    assert_eq!(rig.guest.content("gated.txt"), Some(&b"after its mark"[..]));
    let mut path = vars.as_os_str().to_owned();
    path.push(".share-sync-puts");
    let text = std::fs::read_to_string(path).unwrap();
    assert!(text.lines().any(|line| line.starts_with("mark ")), "{text}");
}

/// Makes a folder writable again when dropped, so a failing test leaves nothing behind.
struct WritableAgain(PathBuf);

impl Drop for WritableAgain {
    fn drop(&mut self) {
        use std::os::unix::fs::PermissionsExt as _;
        let _ = std::fs::set_permissions(&self.0, std::fs::Permissions::from_mode(0o755));
    }
}

#[test]
fn a_put_waits_while_a_state_that_is_off_cannot_be_removed_and_goes_once_it_is() {
    // The state folder turns unwritable: a mark fails (this PUT's, or first a copy's from
    // Windows), and so does removing the state. A PUT sent without its mark, cut short, would
    // leave a guest copy the stale state takes for a guest edit; it waits instead, while the
    // copies from Windows go on.
    use std::os::unix::fs::PermissionsExt as _;
    for windows_first in [false, true] {
        let mut rig = Rig::new(if windows_first { "state-stuck-get" } else { "state-stuck-put" });
        let vm = rig.dir.with_extension("vm");
        let _ = std::fs::remove_dir_all(&vm);
        std::fs::create_dir(&vm).unwrap();
        let vars = vm.join("vars.fd");
        let side = |suffix: &str| {
            let mut path = vars.as_os_str().to_owned();
            path.push(suffix);
            PathBuf::from(path)
        };
        new_session(&mut rig, Some(&vars));
        rig.run(4);
        std::fs::write(rig.dir.join("first.txt"), b"synced").unwrap();
        rig.run(8);
        assert_eq!(rig.guest.content("first.txt"), Some(&b"synced"[..]));
        assert!(side(".share-sync-puts").exists());
        let _writable = WritableAgain(vm.clone());
        std::fs::set_permissions(&vm, std::fs::Permissions::from_mode(0o555)).unwrap();
        if windows_first {
            rig.guest.write("from-windows.txt", b"still fetched");
            rig.run(6);
            assert!(rig.h.share.as_ref().unwrap().sync_state_stuck(), "the copy's mark did not fail");
        }
        std::fs::write(rig.dir.join("held.txt"), b"after the state is gone").unwrap();
        if !windows_first {
            rig.guest.write("from-windows.txt", b"still fetched");
        }
        rig.run(8);
        let puts = &rig.guest.puts;
        assert!(!puts.iter().any(|name| name.ends_with("held.txt")), "windows first {windows_first}: a PUT went out past a stale state: {puts:?}");
        assert!(rig.h.share.as_ref().unwrap().held_put.is_some());
        assert_eq!(rig.host("from-windows.txt").as_deref(), Some(&b"still fetched"[..]), "the copies from Windows stopped");
        std::fs::set_permissions(&vm, std::fs::Permissions::from_mode(0o755)).unwrap();
        rig.run(4);
        assert_eq!(rig.guest.content("held.txt"), Some(&b"after the state is gone"[..]));
        for suffix in [".share-sync", ".share-sync-puts"] {
            assert!(!side(suffix).exists(), "{suffix} outlived the state");
        }
        rig.h.share = None;
        std::fs::remove_dir_all(&vm).unwrap();
    }
}

#[test]
fn a_versions_write_in_flight_when_the_state_turns_off_leaves_no_file_behind() {
    use crate::agent_console::state::sync_file::SyncStateFile;
    use std::sync::atomic::Ordering;
    let rig = Rig::new("state-off-race");
    let vars = vars(&rig);
    let (mut file, _, _, _) = SyncStateFile::open(&vars, &rig.dir, ROOT);
    let mut engine = ShareSync::new(512);
    let marks = file.marks();
    marks.hold.store(true, Ordering::Release);
    let now = Instant::now();
    engine.put_confirmed("doc.bin", 3, Some(1_794_096_312_123), now);
    assert!(file.flush(&mut engine, now), "a versions write queued (held in the state thread)");
    file.turn_off();
    assert!(file.invalidate().unwrap());
    // A large copy from Windows published now marks nothing (and goes on: mark_fetched).
    assert!(crate::agent_console::state::sync_file::mark(&marks, ["fetched.bin"]).is_err());
    marks.hold.store(false, Ordering::Release);
    file.join_writer();
    for suffix in [".share-sync", ".share-sync-puts"] {
        let mut path = vars.as_os_str().to_owned();
        path.push(suffix);
        assert!(!Path::new(&path).exists(), "{suffix} written after the state was removed");
    }
}

#[test]
fn a_mac_edit_made_while_a_preferred_guest_copy_is_fetched_wins_and_is_sent() {
    // Codex on #572: the first scan found the Mac copy at its last synced version, so the
    // guest's edit was preferred; the Mac file changed while that copy was fetched. Without a
    // check right before the publish, the guest copy replaced the Mac edit. A Mac file deleted
    // meanwhile is not an edit to keep: the guest's edit wins over the deletion, as always.
    for deleted in [false, true] {
        let (mut rig, vars) = synced_from_guest("mac-edit-mid-fetch", now_ms() - 2 * HOUR_MS, true);
        settle(&mut rig);
        rig.guest.write("doc.bin", b"new version, longer");
        rig.guest.stamps.insert("DOC.BIN".into(), now_ms() - HOUR_MS);
        let mac = rig.dir.join("doc.bin");
        rig.guest.on_get = Some(Box::new(move |name: &str| {
            if name == "doc.bin" && !deleted {
                std::fs::write(&mac, b"edited on the Mac mid-fetch").unwrap();
            } else if name == "doc.bin" {
                let _ = std::fs::remove_file(&mac);
            }
        }));
        let fetches = |rig: &Rig| rig.guest.gets.iter().filter(|name| *name == "doc.bin").count();
        let before = fetches(&rig);
        new_session(&mut rig, Some(&vars));
        rig.run(16);
        let want: &[u8] = if deleted { b"new version, longer" } else { b"edited on the Mac mid-fetch" };
        assert_eq!(fetches(&rig), before + 1, "deleted {deleted}: not fetched once: {:?}", rig.guest.gets);
        assert_eq!(rig.host("doc.bin").as_deref(), Some(want), "deleted {deleted}: on the Mac");
        assert_eq!(rig.guest.content("doc.bin"), Some(want), "deleted {deleted}: in Windows");
    }
}

#[test]
fn a_state_with_an_unusable_marks_file_is_removed_so_a_later_mark_is_not_outranked() {
    // Codex on #572: a valid versions file (seq 5) beside a corrupt marks file. Starting from
    // seq 0 while that versions file survived, the session's first mark (seq 1) was dropped at
    // the next start as older than it, and the cut-short guest copy of the PUT it guarded was
    // fetched over the complete Mac file.
    let (mut rig, vars) = synced_from_guest("unusable-marks", now_ms() - 2 * HOUR_MS, true);
    settle(&mut rig);
    rig.h.share = None;
    let side = |suffix: &str| {
        let mut path = vars.as_os_str().to_owned();
        path.push(suffix);
        PathBuf::from(path)
    };
    let (versions, marks) = (side(".share-sync"), side(".share-sync-puts"));
    let text = std::fs::read_to_string(&versions).unwrap();
    let seq = text.lines().find(|line| line.starts_with("seq ")).unwrap().to_string();
    std::fs::write(&versions, text.replace(&seq, "seq 5")).unwrap();
    std::fs::write(&marks, b"bridgevm-share-puts 1\nnot a state\n").unwrap();
    // The guest copy differs (an older one): with no usable state the Mac copy is sent.
    rig.guest.write("doc.bin", b"reverted, from before");
    rig.guest.stamps.insert("DOC.BIN".into(), now_ms() - 3 * HOUR_MS);
    new_session(&mut rig, Some(&vars));
    // Session start replaces the invalid state with fresh unclean state before any mutation.
    let fresh = std::fs::read_to_string(&versions).unwrap();
    assert!(fresh.contains("seq 0\nsession unclean\n"));
    assert!(!fresh.lines().any(|line| line.starts_with("file ")));
    assert!(!marks.exists(), "the unusable marks file stayed on disk");
    let mut sent = false;
    for _ in 0..16 {
        rig.run(1);
        if rig.guest.puts.iter().any(|name| name == "doc.bin") {
            sent = true;
            break;
        }
    }
    assert!(sent, "the Mac copy was not sent: {:?}", rig.guest.puts);
    // The probe killed right after the PUT went out: the state files as they are now ...
    let on_disk = [&versions, &marks].map(|path| std::fs::read(path).ok());
    rig.h.share = None;
    for (path, bytes) in [&versions, &marks].into_iter().zip(on_disk) {
        match bytes {
            Some(bytes) => std::fs::write(path, bytes).unwrap(),
            None => drop(std::fs::remove_file(path)),
        }
    }
    // ... and the PUT cut short in the guest's cache: a partial copy stamped with its time.
    rig.guest.write("doc.bin", b"old ver");
    rig.guest.stamps.insert("DOC.BIN".into(), now_ms() + 4 * HOUR_MS);
    new_session(&mut rig, Some(&vars));
    rig.run(16);
    assert_kept_beside(&rig, b"old version", b"old ver");
    // The old seq 5 and its versions were discarded; the new PUT's mark was not outranked.
}

/// Clears a file's user-immutable flag when dropped, so a failing test leaves nothing behind.
struct Mutable(std::ffi::CString);

impl Mutable {
    fn set(path: &Path) -> Self {
        let path = std::ffi::CString::new(path.as_os_str().as_encoded_bytes()).unwrap();
        // SAFETY: a valid C path; UF_IMMUTABLE is the owner's own flag.
        assert_eq!(unsafe { libc::chflags(path.as_ptr(), libc::UF_IMMUTABLE as _) }, 0);
        Self(path)
    }
}

impl Drop for Mutable {
    fn drop(&mut self) {
        // SAFETY: as in `set`.
        unsafe { libc::chflags(self.0.as_ptr(), 0) };
    }
}

#[test]
fn an_unusable_state_that_cannot_be_removed_holds_the_puts_until_it_is() {
    // The marks file is corrupt and the versions file cannot be removed (it is immutable), while
    // the folder still takes new files: kept on, the session would number its marks from 0 next
    // to that file. It goes off instead, and PUTs wait until the file is gone.
    let (mut rig, vars) = synced_from_guest("unusable-stuck", now_ms() - 2 * HOUR_MS, true);
    settle(&mut rig);
    rig.h.share = None;
    let side = |suffix: &str| {
        let mut path = vars.as_os_str().to_owned();
        path.push(suffix);
        PathBuf::from(path)
    };
    let (versions, marks) = (side(".share-sync"), side(".share-sync-puts"));
    std::fs::write(&marks, b"not a state\n").unwrap();
    let immutable = Mutable::set(&versions);
    std::fs::write(rig.dir.join("held.txt"), b"after the state is gone").unwrap();
    new_session(&mut rig, Some(&vars));
    rig.run(8);
    assert!(!rig.guest.puts.iter().any(|name| name == "held.txt"), "a PUT went out beside an unusable state");
    assert!(rig.h.share.as_ref().unwrap().sync_state_stuck());
    drop(immutable);
    rig.run(4);
    assert_eq!(rig.guest.content("held.txt"), Some(&b"after the state is gone"[..]));
    assert!(!versions.exists() && !marks.exists());
}

#[test]
fn a_session_that_ended_writes_no_more_marks() {
    // A large copy from Windows publishes on its own thread, with the session's marks: once the
    // session has ended, its late mark must not replace the next session's file.
    let mut rig = Rig::new("ended-session");
    let vars = vars(&rig);
    new_session(&mut rig, Some(&vars));
    rig.run(4);
    std::fs::write(rig.dir.join("a.txt"), b"sent").unwrap();
    rig.run(8);
    let marks = rig.h.share.as_ref().and_then(ShareState::sync_marks).unwrap();
    rig.h.share = None;
    let mut path = vars.as_os_str().to_owned();
    path.push(".share-sync-puts");
    let before = std::fs::read(&path).unwrap();
    assert!(crate::agent_console::state::sync_file::mark(&marks, ["late.bin"]).is_err());
    assert_eq!(std::fs::read(&path).unwrap(), before, "an ended session wrote its marks file");
}

#[test]
fn a_name_whose_put_is_held_is_not_fetched_while_other_windows_files_still_are() {
    // Codex on #572: the state folder turned unwritable mid-session, so this PUT is held while
    // the listings go on. For a name new this session nothing else kept its older guest copy
    // from being fetched over the Mac file the PUT waits to send.
    use std::os::unix::fs::PermissionsExt as _;
    let mut rig = Rig::new("held-put-pull");
    let vm = rig.dir.with_extension("vm");
    let _ = std::fs::remove_dir_all(&vm);
    std::fs::create_dir(&vm).unwrap();
    let vars = vm.join("vars.fd");
    new_session(&mut rig, Some(&vars));
    rig.run(4);
    // A state on disk, so that once the folder is unwritable it cannot be removed either.
    std::fs::write(rig.dir.join("first.txt"), b"synced").unwrap();
    rig.run(8);
    assert_eq!(rig.guest.content("first.txt"), Some(&b"synced"[..]));
    let _writable = WritableAgain(vm.clone());
    std::fs::set_permissions(&vm, std::fs::Permissions::from_mode(0o555)).unwrap();
    std::fs::write(rig.dir.join("conflict.txt"), b"the Mac's, newest").unwrap();
    // Its mark fails on the state thread, then removing the state fails: held, stuck.
    for _ in 0..10 {
        rig.run(1);
        if rig.h.share.as_ref().unwrap().sync_state_stuck() {
            break;
        }
    }
    let share = rig.h.share.as_ref().unwrap();
    assert!(share.sync_state_stuck() && share.held_put.is_some(), "the PUT is not held");
    rig.guest.write("conflict.txt", b"an older guest copy");
    rig.guest.stamps.insert("CONFLICT.TXT".into(), now_ms() - HOUR_MS);
    rig.guest.write("other.txt", b"from windows");
    let gets = rig.guest.gets.len();
    rig.run(8);
    let fetched = &rig.guest.gets[gets..];
    assert!(!fetched.iter().any(|name| name == "conflict.txt"), "fetched while its PUT was held: {fetched:?}");
    assert_eq!(rig.host("conflict.txt").as_deref(), Some(&b"the Mac's, newest"[..]));
    assert_eq!(rig.host("other.txt").as_deref(), Some(&b"from windows"[..]), "the other Windows file stopped");
    std::fs::set_permissions(&vm, std::fs::Permissions::from_mode(0o755)).unwrap();
    rig.run(6);
    assert_eq!(rig.guest.content("conflict.txt"), Some(&b"the Mac's, newest"[..]));
    // The exclusion went with the PUT: a later Windows edit of the name is fetched.
    rig.guest.write("conflict.txt", b"edited in windows afterwards");
    rig.guest.stamps.insert("CONFLICT.TXT".into(), now_ms() + 60_000);
    rig.run(8);
    assert_eq!(rig.host("conflict.txt").as_deref(), Some(&b"edited in windows afterwards"[..]));
    rig.h.share = None;
    std::fs::remove_dir_all(&vm).unwrap();
}

#[test]
fn a_mac_edit_made_after_a_preferred_copy_failed_to_publish_survives_its_retry() {
    // Codex on #572: the publish of a preferred guest copy failed (the Mac folder took no new
    // file for a while). The guard went with that first attempt, the scan skipped the name as
    // a failed write, and the retry replaced the Mac edit made meanwhile.
    use std::os::unix::fs::PermissionsExt as _;
    let (mut rig, vars) = synced_from_guest("preferred-retry", now_ms() - 2 * HOUR_MS, true);
    settle(&mut rig);
    rig.guest.write("doc.bin", b"new version, longer");
    rig.guest.stamps.insert("DOC.BIN".into(), now_ms() - HOUR_MS);
    let fetches = |rig: &Rig| rig.guest.gets.iter().filter(|name| *name == "doc.bin").count();
    let before = fetches(&rig);
    let _writable = WritableAgain(rig.dir.clone());
    std::fs::set_permissions(&rig.dir, std::fs::Permissions::from_mode(0o555)).unwrap();
    new_session(&mut rig, Some(&vars));
    rig.run(8);
    assert!(fetches(&rig) > before, "the preferred copy was not fetched");
    assert_eq!(rig.host("doc.bin").as_deref(), Some(&b"old version"[..]), "the publish did not fail");
    std::fs::write(rig.dir.join("doc.bin"), b"edited on the Mac meanwhile").unwrap();
    std::fs::set_permissions(&rig.dir, std::fs::Permissions::from_mode(0o755)).unwrap();
    rig.run(16);
    assert_eq!(rig.host("doc.bin").as_deref(), Some(&b"edited on the Mac meanwhile"[..]), "the retry replaced the Mac edit");
    assert_eq!(rig.guest.content("doc.bin"), Some(&b"edited on the Mac meanwhile"[..]), "the Mac edit was not sent");
}

#[test]
fn a_session_end_waits_for_a_mark_being_written_and_none_lands_after_it() {
    // Codex on #572: a large copy's stage writer past its `off` check when the session ended
    // could still rename its marks file in after the next session had written its own.
    use crate::agent_console::state::sync_file::{mark, SyncStateFile};
    use std::sync::atomic::Ordering;
    let rig = Rig::new("finish-drains");
    let vars = vars(&rig);
    let (file, _, _, _) = SyncStateFile::open(&vars, &rig.dir, ROOT);
    let marks = file.marks();
    let mut path = vars.as_os_str().to_owned();
    path.push(".share-sync-puts");
    let path = PathBuf::from(path);
    marks.hold_write.store(true, Ordering::Release);
    std::thread::scope(|scope| {
        let writer = scope.spawn(|| mark(&marks, ["fetched.bin"]));
        let until = Instant::now() + Duration::from_secs(5);
        while !marks.parked.load(Ordering::Acquire) && Instant::now() < until {
            std::thread::sleep(Duration::from_millis(1));
        }
        assert!(marks.parked.load(Ordering::Acquire), "the mark write did not reach its hold");
        let (done, finished) = std::sync::mpsc::channel();
        let mut file = file;
        scope.spawn(move || {
            file.finish(&mut ShareSync::new(512));
            done.send(()).unwrap();
        });
        let early = finished.recv_timeout(Duration::from_millis(200));
        marks.hold_write.store(false, Ordering::Release);
        assert!(early.is_err(), "the session ended while a mark was being written");
        finished.recv_timeout(Duration::from_secs(5)).expect("the session did not end");
        assert!(writer.join().unwrap().is_ok());
    });
    let before = std::fs::read(&path).expect("the mark written before the end");
    assert!(mark(&marks, ["later.bin"]).is_err());
    assert_eq!(std::fs::read(&path).unwrap(), before, "a mark landed after the session ended");
}

#[test]
fn a_preferred_copy_the_guest_stops_listing_after_a_failed_publish_gives_way_to_the_mac_copy() {
    // Codex on #572: the publish of a preferred guest copy failed (it waits for a retry), then a
    // listing left the name out. That dropped the guard but kept the failed write, so scans
    // skipped the Mac file even once edited, and when the guest copy was listed again its retry
    // replaced the Mac edit.
    use std::os::unix::fs::PermissionsExt as _;
    let (mut rig, vars) = synced_from_guest("preferred-unlisted", now_ms() - 2 * HOUR_MS, true);
    settle(&mut rig);
    rig.guest.write("doc.bin", b"new version, longer");
    rig.guest.stamps.insert("DOC.BIN".into(), now_ms() - HOUR_MS);
    let fetches = |rig: &Rig| rig.guest.gets.iter().filter(|name| *name == "doc.bin").count();
    let before = fetches(&rig);
    let _writable = WritableAgain(rig.dir.clone());
    std::fs::set_permissions(&rig.dir, std::fs::Permissions::from_mode(0o555)).unwrap();
    new_session(&mut rig, Some(&vars));
    rig.run(8);
    assert!(fetches(&rig) > before, "the preferred copy was not fetched");
    assert_eq!(rig.host("doc.bin").as_deref(), Some(&b"old version"[..]), "the publish did not fail");
    let preferred = |rig: &Rig| rig.h.share.as_ref().unwrap().engine.preferred_mac_stat("doc.bin").is_some();
    assert!(preferred(&rig));
    // A listing without the guest copy (gone for a moment, as in a rename and back).
    let i = rig.guest.find("doc.bin").unwrap();
    let hidden = rig.guest.files.remove(i);
    for _ in 0..12 {
        rig.run(1);
        if !preferred(&rig) {
            break;
        }
    }
    assert!(!preferred(&rig), "no listing without the name");
    let deletes = rig.h.queue.iter().any(|req| matches!(req, ServiceReq::ShareDel { name, .. } if name == "doc.bin"));
    assert!(!deletes, "the Mac file was taken for a guest deletion");
    assert_eq!(rig.host("doc.bin").as_deref(), Some(&b"old version"[..]));
    // The Mac file edited, the folder writable again, the guest copy listed again as it was.
    std::fs::write(rig.dir.join("doc.bin"), b"edited on the Mac afterwards").unwrap();
    std::fs::set_permissions(&rig.dir, std::fs::Permissions::from_mode(0o755)).unwrap();
    if rig.guest.find("doc.bin").is_none() {
        rig.guest.files.push(hidden);
    }
    rig.run(16);
    assert_eq!(rig.host("doc.bin").as_deref(), Some(&b"edited on the Mac afterwards"[..]), "the guest copy replaced the Mac edit");
    assert_eq!(rig.guest.content("doc.bin"), Some(&b"edited on the Mac afterwards"[..]), "the Mac edit was not sent");
}

/// Before 2026-12-25 a Discard changes session wrote its versions beside the VM's own vars, which stayed when its
/// disk went: Windows was back at v0, the state at v2, and v0 went over the Mac's v2 as a Windows edit.
#[test]
fn a_state_a_discarded_session_left_behind_never_brings_an_old_windows_file_to_the_mac() {
    let v0 = now_ms() - 3 * HOUR_MS;
    let (mut rig, vars) = synced_from_guest("discarded", v0, true);
    for (text, ms) in [("version one", v0 + HOUR_MS), ("version two!", v0 + 2 * HOUR_MS)] {
        rig.guest.write("doc.bin", text.as_bytes());
        rig.guest.stamps.insert("DOC.BIN".into(), ms);
        settle(&mut rig);
    }
    new_session(&mut rig, Some(&vars));
    rig.h.share = None;
    let mut versions = vars.as_os_str().to_owned();
    versions.push(".share-sync");
    let text = std::fs::read_to_string(&versions).unwrap().replace("session unclean", "session clean");
    let (_, rest) = text.split_once('\n').unwrap();
    std::fs::write(&versions, format!("bridgevm-share-sync 2\n{rest}")).unwrap();
    rig.guest.write("doc.bin", b"old version");
    rig.guest.stamps.insert("DOC.BIN".into(), v0);
    new_session(&mut rig, Some(&vars));
    rig.run(16);
    assert_eq!(rig.host("doc.bin").as_deref(), Some(&b"version two!"[..]), "the discarded disk's file replaced the Mac's");
    assert_eq!(rig.host_names(), ["doc.bin"], "an old Windows version was kept as a copy");
    assert_eq!(rig.guest.content("doc.bin"), Some(&b"version two!"[..]));
}

/// Both sides changed while no session ran: the Mac's version takes the name, the Windows one stays beside it,
/// with a saved state, after an upload Windows refused, and without a state when the Windows file is the newer.
#[test]
fn a_windows_edit_the_mac_never_saw_is_kept_beside_when_the_mac_file_changed_too() {
    for case in ["state", "refused", "no-state"] {
        let (mut rig, vars) = synced_from_guest(&format!("both-{case}"), now_ms() - HOUR_MS, true);
        settle(&mut rig);
        if case == "refused" {
            rig.guest.failing.insert("doc.bin".into());
        }
        std::fs::write(rig.dir.join("doc.bin"), b"edited on the Mac").unwrap();
        if case == "refused" {
            rig.run(4);
            rig.guest.failing.clear();
        }
        rig.guest.write("doc.bin", b"edited in Windows");
        rig.guest.stamps.insert("DOC.BIN".into(), now_ms() + HOUR_MS);
        new_session(&mut rig, (case != "no-state").then_some(vars.as_path()));
        rig.run(24);
        assert_eq!(rig.host("doc.bin").as_deref(), Some(&b"edited on the Mac"[..]), "{case}");
        assert_eq!(rig.guest.content("doc.bin"), Some(&b"edited on the Mac"[..]), "{case}");
        assert_eq!(rig.host("doc (Windows copy).bin").as_deref(), Some(&b"edited in Windows"[..]), "{case}: the Windows edit was lost");
        let names = rig.host_names();
        new_session(&mut rig, Some(&vars));
        rig.run(16);
        assert_eq!(rig.host_names(), names, "{case}: another copy at the next start");
    }
}

#[test]
fn a_similarly_named_sibling_is_not_a_backup_of_the_windows_save() {
    let mut rig = Rig::new("copy-lookalike");
    let other = "doc (Windows copy) notes.bin";
    std::fs::write(rig.dir.join("doc.bin"), b"Mac original").unwrap();
    std::fs::write(rig.dir.join(other), b"notes").unwrap();
    let stamp = now_ms() + HOUR_MS;
    let time = std::time::UNIX_EPOCH + Duration::from_millis(stamp as u64);
    std::fs::File::options().write(true).open(rig.dir.join(other)).unwrap().set_modified(time).unwrap();
    rig.guest.write("doc.bin", b"saved");
    rig.guest.stamps.insert("DOC.BIN".into(), stamp);
    new_session(&mut rig, None);
    rig.run(24);
    assert_eq!(rig.host(other).as_deref(), Some(&b"notes"[..]));
    assert_eq!(rig.guest.content("doc.bin"), Some(&b"Mac original"[..]));
    let backup = "doc (Windows copy).bin";
    assert_eq!(rig.host(backup).as_deref(), Some(&b"saved"[..]));

    // A real numbered copy, on the other hand, still covers a rollback of Windows.
    std::fs::rename(rig.dir.join(backup), rig.dir.join("doc (Windows copy 2).bin")).unwrap();
    std::fs::remove_file(rig.dir.join(other)).unwrap();
    rig.guest = NtfsGuest::default();
    rig.guest.write("doc.bin", b"saved");
    rig.guest.stamps.insert("DOC.BIN".into(), stamp);
    new_session(&mut rig, None);
    rig.run(24);
    assert_eq!(rig.host_names(), ["doc (Windows copy 2).bin", "doc.bin"]);
}

/// With Discard changes on, Windows starts every time with the same old disk, and maybe no saved state.
#[test]
fn a_windows_file_kept_beside_once_is_not_kept_again_at_every_start() {
    let v0 = now_ms() - HOUR_MS;
    let (mut rig, _) = synced_from_guest("copy-once", v0, false);
    std::fs::write(rig.dir.join("doc.bin"), b"an older file put here").unwrap();
    let older = std::time::UNIX_EPOCH + Duration::from_millis((v0 - HOUR_MS) as u64);
    std::fs::File::options().write(true).open(rig.dir.join("doc.bin")).unwrap().set_modified(older).unwrap();
    for start in 0..3 {
        rig.guest = NtfsGuest::default();
        rig.guest.write("doc.bin", b"old version");
        rig.guest.stamps.insert("DOC.BIN".into(), v0);
        new_session(&mut rig, None);
        rig.run(24);
        assert_eq!(rig.host_names(), ["doc (Windows copy).bin", "doc.bin"], "start {start}");
        assert_eq!(rig.host("doc.bin").as_deref(), Some(&b"an older file put here"[..]));
    }
}

/// The same with the drive plugged in after each start, on drives that keep file times to the
/// millisecond, to 10 ms (exFAT) and to 2 s (FAT).
#[test]
fn a_windows_file_kept_beside_once_is_not_kept_again_when_the_drive_comes_late() {
    let v0 = (now_ms() - 2 * HOUR_MS) / 2_000 * 2_000 + 1_239;
    let names: Vec<String> = (0..6).map(|i| format!("doc{i}.bin")).collect();
    let round = |rig: &Rig, step: u128| {
        for name in rig.host_names() {
            let path = rig.dir.join(name);
            let ms = file_mtime_ms(&path).unwrap() / step * step;
            let time = std::time::UNIX_EPOCH + Duration::from_millis(ms as u64);
            std::fs::File::options().write(true).open(path).unwrap().set_modified(time).unwrap();
        }
    };
    for (step, late) in [(1, true), (10, true), (2_000, true), (10, false), (2_000, false)] {
        let mut rig = Rig::new(&format!("copy-once-late-{step}-{late}"));
        let away = rig.dir.with_extension("away");
        // Newer in Windows for a drive there from the start, which keeps no older one.
        let mac = if late { v0 + HOUR_MS } else { v0 - HOUR_MS };
        for name in &names {
            std::fs::write(rig.dir.join(name), b"the Mac's file").unwrap();
            let time = std::time::UNIX_EPOCH + Duration::from_millis(mac as u64);
            std::fs::File::options().write(true).open(rig.dir.join(name)).unwrap().set_modified(time).unwrap();
        }
        for start in 0..4 {
            rig.h.share = None;
            round(&rig, step);
            rig.guest = NtfsGuest::default();
            for name in &names {
                rig.guest.write(name, b"old version");
                rig.guest.stamps.insert(name.to_uppercase(), v0);
            }
            if late {
                std::fs::rename(&rig.dir, &away).unwrap();
            }
            new_session(&mut rig, None);
            if late {
                rig.run(3);
                std::fs::rename(&away, &rig.dir).unwrap();
            }
            rig.run(60);
            assert_eq!(rig.host_names().len(), 12, "step {step}, late {late}, start {start}: {:?}", rig.host_names());
            for name in &names {
                assert_eq!(rig.host(name).as_deref(), Some(&b"the Mac's file"[..]));
                assert_eq!(rig.guest.content(name), Some(&b"the Mac's file"[..]));
                let copy = name.replace(".bin", " (Windows copy).bin");
                assert_eq!(rig.host(&copy).as_deref(), Some(&b"old version"[..]));
            }
        }
        // An edit within the same rounding step is not the kept version.
        rig.h.share = None;
        round(&rig, step);
        rig.guest = NtfsGuest::default();
        rig.guest.write("doc0.bin", b"new version");
        rig.guest.stamps.insert("DOC0.BIN".into(), v0 + 2_000);
        new_session(&mut rig, None);
        rig.run(60);
        let kept = rig.host_names().iter().any(|name| rig.host(name).as_deref() == Some(&b"new version"[..]));
        assert!(kept || late, "step {step}: a Windows edit is taken for the copy kept before");
    }
}
