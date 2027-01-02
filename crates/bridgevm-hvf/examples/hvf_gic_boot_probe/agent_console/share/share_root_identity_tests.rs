//! Root replacement must not turn a temporary empty directory into guest deletions.

use super::*;
use std::os::unix::fs::symlink;
#[path = "share_root_feedback_service_tests.rs"]
mod feedback_service;

struct OwnedHolder(PathBuf);

impl OwnedHolder {
    fn new(label: &str) -> Self {
        for nonce in 0..128 {
            let path = std::env::temp_dir().join(format!(
                "bvagent-root-identity-{label}-{}-{nonce}",
                std::process::id()
            ));
            match std::fs::create_dir(&path) {
                Ok(()) => return Self(path),
                Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {}
                Err(error) => panic!("create owned holder: {error}"),
            }
        }
        panic!("no fresh holder available");
    }

    fn replace_root(&self, rig: &Rig) -> PathBuf {
        let original = self.0.join("original");
        std::fs::rename(&rig.dir, &original).unwrap();
        std::fs::create_dir(&rig.dir).unwrap();
        original
    }
}

impl Drop for OwnedHolder {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn restore_root(rig: &Rig, original: &Path) {
    std::fs::remove_dir(&rig.dir).unwrap();
    std::fs::rename(original, &rig.dir).unwrap();
}

fn pump(rig: &mut Rig) -> Vec<String> {
    let mut sent = Vec::new();
    rig.h.service_pump_with_sender(rig.now, &mut |bytes| {
        sent.push(String::from_utf8(bytes.to_vec()).unwrap())
    });
    sent
}

#[test]
fn a_replacement_empty_root_keeps_guest_data_and_recovers_on_the_original() {
    let mut rig = Rig::synced("root-replaced", "a.txt", b"original A");
    let holder = OwnedHolder::new("replacement");
    let original = holder.replace_root(&rig);
    rig.run(12);
    assert_eq!(rig.guest.content("a.txt"), Some(&b"original A"[..]));
    assert_eq!(
        std::fs::read(original.join("a.txt")).unwrap(),
        b"original A"
    );
    assert!(rig.host_names().is_empty());
    restore_root(&rig, &original);
    rig.guest.write("a.txt", b"guest edit after restoration");
    rig.run(12);
    assert_eq!(
        rig.host("a.txt").as_deref(),
        Some(&b"guest edit after restoration"[..])
    );
    rig.assert_settled();
}

#[test]
fn a_queued_guest_delete_waits_for_the_original_root_to_return() {
    let mut rig = Rig::synced("root-queued-delete", "a.txt", b"A");
    std::fs::remove_file(rig.dir.join("a.txt")).unwrap();
    assert!(rig.h.enqueue_one_share_host_change(rig.now));
    assert!(matches!(rig.h.queue.front(), Some(ServiceReq::ShareDel {
        name, direction: ShareDelDirection::HostToGuest
    }) if name == "a.txt"));
    let holder = OwnedHolder::new("queued-delete");
    let original = holder.replace_root(&rig);
    assert!(
        pump(&mut rig).is_empty(),
        "queued DEL escaped through a replaced root"
    );
    assert!(rig.h.in_flight.is_none());
    assert_eq!(rig.guest.content("a.txt"), Some(&b"A"[..]));
    restore_root(&rig, &original);
    let sent = pump(&mut rig);
    assert_eq!(sent.len(), 1);
    assert!(sent[0].starts_with(&format!("DEL {} 1 ", base64_encode(format!("{ROOT}\\a.txt").as_bytes()))));
    for reply in rig.guest.reply(&sent[0]) {
        rig.h.handle_service_reply(&reply, None, None, rig.now);
    }
    assert!(rig.guest.content("a.txt").is_none());
    assert!(rig.h.in_flight.is_none());
}

#[test]
fn a_finder_drop_finishes_while_a_delete_waits_for_its_original_folder() {
    let mut rig = Rig::synced("delete-drop", "a.txt", b"A");
    std::fs::remove_file(rig.dir.join("a.txt")).unwrap();
    assert!(rig.h.enqueue_one_share_host_change(rig.now));
    let holder = OwnedHolder::new("delete-drop");
    let original = holder.replace_root(&rig);
    let staging = holder.0.join("staging");
    std::fs::create_dir(&staging).unwrap();
    std::fs::write(staging.join("note.txt"), b"hello").unwrap();
    rig.h.drops.submit(&format!("job-drop {}", base64_encode(staging.to_str().unwrap().as_bytes())));
    rig.h.enqueue_file_drop(rig.now);
    assert_eq!(pump(&mut rig), ["DROPCAPS\n"]);
    rig.h.handle_service_reply("BVDROP_CAPS 1", None, None, rig.now);
    let until = Instant::now() + Duration::from_secs(5);
    while rig.h.queue.len() == 1 {
        rig.h.enqueue_file_drop(rig.now);
        assert!(Instant::now() < until, "staging scan timed out");
        std::thread::park_timeout(Duration::from_millis(1));
    }
    let name = base64_encode(b"note.txt");
    assert_eq!(pump(&mut rig), [format!("DROPBEG {name} 5\n")]);
    for (reply, expected) in [
        (format!("OK DROPBEG {name}"), "DROPCHUNK 0 8\naGVsbG8=\n"),
        ("OK DROPCHUNK 0".to_owned(), "DROPEND 1\n"),
    ] {
        rig.h.handle_service_reply(&reply, None, None, rig.now);
        rig.h.enqueue_file_drop(rig.now);
        assert_eq!(pump(&mut rig), [expected]);
    }
    rig.h.handle_service_reply("OK DROPEND 5", None, None, rig.now);
    rig.h.enqueue_file_drop(rig.now);
    assert!(!rig.h.drops.is_running());
    assert!(rig.h.in_flight.is_none());
    assert!(pump(&mut rig).is_empty());
    assert_eq!(rig.guest.content("a.txt"), Some(&b"A"[..]));
    restore_root(&rig, &original);
    let sent = pump(&mut rig);
    assert_eq!(sent.len(), 1);
    assert!(sent[0].starts_with("DEL "));
}

#[test]
fn a_mac_file_restored_while_its_deletion_is_queued_stays_and_the_queue_goes_on() {
    let mut rig = Rig::synced("restored-queued-delete", "a.txt", b"A");
    let holder = OwnedHolder::new("restored-queued");
    let aside = holder.0.join("a.txt");
    std::fs::rename(rig.dir.join("a.txt"), &aside).unwrap();
    assert!(rig.h.enqueue_one_share_host_change(rig.now));
    assert!(matches!(rig.h.queue.front(), Some(ServiceReq::ShareDel { .. })));
    rig.h.queue.push_back(ServiceReq::ShareLs);
    std::fs::rename(&aside, rig.dir.join("a.txt")).unwrap();
    assert!(pump(&mut rig).is_empty());
    let sent = pump(&mut rig);
    assert!(sent.len() == 1 && sent[0].starts_with("LSR "), "the deletion still blocks the queue: {sent:?}");
    for reply in rig.guest.reply(&sent[0]) {
        rig.h.handle_service_reply(&reply, None, None, rig.now);
    }
    rig.run(12);
    assert_eq!(rig.host("a.txt").as_deref(), Some(&b"A"[..]));
    assert_eq!(rig.guest.content("a.txt"), Some(&b"A"[..]));
    rig.guest.write("a.txt", b"Windows edit");
    rig.run(12);
    assert_eq!(rig.host("a.txt").as_deref(), Some(&b"Windows edit"[..]));
    rig.assert_settled();
}

/// The deletion reached Windows but its reply did not come back: Windows may lack the file, which
/// is no deletion made there.
#[test]
fn a_mac_file_restored_while_its_sent_deletion_stalls_stays_on_both_sides() {
    for landed in [true, false] {
        let mut rig = Rig::synced(&format!("restored-stalled-{landed}"), "a.txt", b"A");
        let holder = OwnedHolder::new("restored-stalled");
        let aside = holder.0.join("a.txt");
        std::fs::rename(rig.dir.join("a.txt"), &aside).unwrap();
        assert!(rig.h.enqueue_one_share_host_change(rig.now));
        let sent = pump(&mut rig);
        assert!(sent.len() == 1 && sent[0].starts_with("DEL "), "{sent:?}");
        if landed {
            rig.guest.reply(&sent[0]);
            assert!(rig.guest.content("a.txt").is_none());
        } else {
            rig.guest.write("a.txt", b"Windows edit");
        }
        std::fs::rename(&aside, rig.dir.join("a.txt")).unwrap();
        for _ in 0..3 {
            rig.now += SERVICE_OVERDUE_INTERVAL;
            assert!(pump(&mut rig).is_empty());
        }
        assert!(rig.h.in_flight.is_none() && rig.h.queue.is_empty(), "the deletion still blocks the queue");
        rig.run(24);
        assert_eq!(rig.host("a.txt").as_deref(), Some(&b"A"[..]), "landed={landed}");
        assert_eq!(rig.guest.content("a.txt"), Some(&b"A"[..]), "landed={landed}");
        if !landed {
            assert_eq!(rig.host("a (Windows copy).txt").as_deref(), Some(&b"Windows edit"[..]));
        }
        rig.assert_settled();
    }
}

#[test]
fn deleting_the_last_file_in_the_same_root_still_deletes_the_guest_copy() {
    let mut rig = Rig::synced("root-real-empty", "a.txt", b"A");
    let identity = std::fs::metadata(&rig.dir).unwrap();
    std::fs::remove_file(rig.dir.join("a.txt")).unwrap();
    rig.run(12);
    assert!(rig.guest.content("a.txt").is_none());
    assert!(rig.host_names().is_empty());
    let current = std::fs::metadata(&rig.dir).unwrap();
    assert_eq!(
        (current.dev(), current.ino()),
        (identity.dev(), identity.ino())
    );
    rig.assert_settled();
}

#[test]
fn a_selected_symlink_root_accepts_its_original_target_and_refuses_a_swapped_target() {
    let mut rig = Rig::new("root-link");
    let holder = OwnedHolder::new("link");
    let original = holder.0.join("original");
    std::fs::rename(&rig.dir, &original).unwrap();
    symlink(&original, &rig.dir).unwrap();
    rig.h.share = Some(ShareState::new(
        ShareSync::new(512),
        rig.dir.clone(),
        ROOT.into(),
        Duration::from_millis(500),
    ));
    std::fs::write(rig.dir.join("a.txt"), b"linked A").unwrap();
    rig.run(12);
    assert_eq!(rig.guest.content("a.txt"), Some(&b"linked A"[..]));
    let empty = holder.0.join("empty");
    std::fs::create_dir(&empty).unwrap();
    std::fs::remove_file(&rig.dir).unwrap();
    symlink(&empty, &rig.dir).unwrap();
    rig.run(12);
    assert_eq!(rig.guest.content("a.txt"), Some(&b"linked A"[..]));
    assert_eq!(std::fs::read(original.join("a.txt")).unwrap(), b"linked A");
    std::fs::remove_file(&rig.dir).unwrap();
    symlink(&original, &rig.dir).unwrap();
    rig.guest
        .write("a.txt", b"guest edit through restored link");
    rig.run(12);
    assert_eq!(
        std::fs::read(original.join("a.txt")).unwrap(),
        b"guest edit through restored link"
    );
    rig.assert_settled();
}

/// The drive goes: the held descriptor dies and the path is gone. `replug` brings it back.
fn unplug(rig: &mut Rig, holder: &OwnedHolder) -> PathBuf {
    let drive = holder.0.join("drive");
    std::fs::rename(&rig.dir, &drive).unwrap();
    rig.h.share.as_mut().unwrap().unplug_root();
    rig.run(4);
    drive
}

fn replug(rig: &Rig, drive: &Path) {
    std::fs::rename(drive, &rig.dir).unwrap();
}

fn set_mtime(path: &Path, seconds: u64) {
    let time = std::time::UNIX_EPOCH + Duration::from_secs(seconds);
    std::fs::File::options().write(true).open(path).unwrap().set_modified(time).unwrap();
}

fn still_settling(rig: &Rig) -> bool {
    !rig.h.share.as_ref().unwrap().returned_files.is_empty()
}

#[test]
fn a_returned_drive_syncs_both_ways_and_deletes_nothing_in_windows() {
    let mut rig = Rig::new("root-returned");
    // FSEvents of the old mount reports nothing about the returned one.
    let changes = std::sync::Arc::new(std::sync::atomic::AtomicU64::new(0));
    rig.h.share.as_mut().unwrap().host_watch = HostWatch::manual(changes);
    for name in ["windows.txt", "mac.txt", "both.txt", "lost.txt", "touched.txt", "rolled-back.txt"] {
        std::fs::write(rig.dir.join(name), b"synced").unwrap();
    }
    rig.run(24);
    assert_eq!(rig.guest.files.len(), 6);
    let holder = OwnedHolder::new("returned");
    let _ = ShareState::take_root_notices();
    let drive = unplug(&mut rig, &holder);
    rig.guest.write("windows.txt", b"Windows edit");
    rig.guest.write("both.txt", b"Windows side");
    rig.guest.write("touched.txt", b"synced");
    rig.run(6);
    std::fs::write(drive.join("mac.txt"), b"Mac edit").unwrap();
    std::fs::write(drive.join("both.txt"), b"Mac side").unwrap();
    std::fs::write(drive.join("new.txt"), b"new on the Mac").unwrap();
    std::fs::remove_file(drive.join("lost.txt")).unwrap();
    std::fs::remove_file(drive.join("touched.txt")).unwrap();
    std::fs::write(drive.join("rolled-back.txt"), b"before").unwrap();
    set_mtime(&drive.join("rolled-back.txt"), 1_000_000_000);
    replug(&rig, &drive);
    rig.run(60);
    assert_eq!(ShareState::take_root_notices(), [
        "BVAGENT SHARE root-state blocked",
        "BVAGENT SHARE root-state ready"
    ]);
    for (name, bytes) in [
        ("windows.txt", "Windows edit"),
        ("mac.txt", "Mac edit"),
        ("new.txt", "new on the Mac"),
        ("both.txt", "Mac side"),
        ("both (Windows copy).txt", "Windows side"),
        ("lost.txt", "synced"),
        ("touched.txt", "synced"),
        ("rolled-back.txt", "before"),
        ("rolled-back (Windows copy).txt", "synced"),
    ] {
        assert_eq!(rig.host(name).as_deref(), Some(bytes.as_bytes()), "{name} on the Mac");
        assert_eq!(rig.guest.content(name), Some(bytes.as_bytes()), "{name} in Windows");
    }
    assert_eq!(rig.guest.files.len(), 9);
    rig.assert_settled();
    assert!(!still_settling(&rig));
}

/// With a symlink where a folder was, a later Mac deletion still goes to Windows, and a file
/// hidden by the unreadable name is not taken for one.
#[test]
fn after_a_return_only_files_seen_on_the_drive_can_be_deleted() {
    let mut rig = Rig::new("root-returned-delete");
    std::fs::create_dir(rig.dir.join("sub")).unwrap();
    for name in ["a.txt", "b.txt", "sub/hidden.txt"] {
        std::fs::write(rig.dir.join(name), b"synced").unwrap();
    }
    rig.run(16);
    let holder = OwnedHolder::new("returned-delete");
    let drive = unplug(&mut rig, &holder);
    std::fs::remove_dir_all(drive.join("sub")).unwrap();
    symlink("nowhere", drive.join("sub")).unwrap();
    replug(&rig, &drive);
    rig.run(12);
    std::fs::remove_file(rig.dir.join("a.txt")).unwrap();
    rig.run(12);
    assert!(rig.guest.content("a.txt").is_none(), "a deletion after the return");
    std::fs::remove_file(rig.dir.join("sub")).unwrap();
    rig.run(16);
    assert_eq!(rig.host("sub/hidden.txt").as_deref(), Some(&b"synced"[..]));
    assert_eq!(rig.guest.content("sub\\hidden.txt"), Some(&b"synced"[..]));
    rig.assert_settled();
}

#[test]
fn another_folder_or_volume_stays_blocked_after_an_unplug() {
    for (case, volume) in [("folder", None), ("volume", Some(Some([7; 16]))), ("no-uuid", Some(None))] {
        let mut rig = Rig::synced(&format!("root-other-{case}"), "a.txt", b"A");
        let holder = OwnedHolder::new(case);
        if let Some(volume) = volume {
            rig.h.share.as_mut().unwrap().set_root_volume(volume);
        }
        let drive = unplug(&mut rig, &holder);
        match volume {
            Some(_) => replug(&rig, &drive),
            None => std::fs::create_dir(&rig.dir).unwrap(),
        }
        std::fs::write(rig.dir.join("other.txt"), b"other").unwrap();
        rig.guest.write("a.txt", b"Windows edit");
        rig.run(12);
        assert_eq!(rig.guest.content("a.txt"), Some(&b"Windows edit"[..]), "{case}");
        assert!(rig.guest.content("other.txt").is_none(), "{case}");
        assert_ne!(rig.host("a.txt").as_deref(), Some(&b"Windows edit"[..]), "{case}");
    }
}

/// The drive holds an older file, and Windows deleted or renamed its own meanwhile.
#[test]
fn an_older_file_on_a_returned_drive_that_windows_deleted_syncs_again() {
    for renamed in [false, true] {
        let mut rig = Rig::synced(&format!("root-returned-older-{renamed}"), "a.txt", b"synced");
        let holder = OwnedHolder::new("returned-older");
        let drive = unplug(&mut rig, &holder);
        std::fs::write(drive.join("a.txt"), b"before").unwrap();
        set_mtime(&drive.join("a.txt"), 1_000_000_000);
        rig.guest.files.clear();
        if renamed {
            rig.guest.write("b.txt", b"synced");
        }
        rig.run(4);
        replug(&rig, &drive);
        rig.run(16);
        assert_eq!(rig.host("a.txt").as_deref(), Some(&b"before"[..]));
        assert_eq!(rig.guest.content("a.txt"), Some(&b"before"[..]), "renamed={renamed}");
        std::fs::write(rig.dir.join("a.txt"), b"Mac edit").unwrap();
        rig.run(12);
        assert_eq!(rig.guest.content("a.txt"), Some(&b"Mac edit"[..]), "renamed={renamed}");
        rig.guest.write("a.txt", b"Windows edit");
        rig.run(12);
        assert_eq!(rig.host("a.txt").as_deref(), Some(&b"Windows edit"[..]), "renamed={renamed}");
        assert_eq!(rig.host("b.txt").is_some(), renamed);
        rig.assert_settled();
    }
}

/// A symlink is never readable. It keeps nothing waiting unless a synced file may be under it.
#[test]
fn an_unreadable_name_on_a_returned_drive_does_not_keep_the_return_unsettled() {
    let mut rig = Rig::synced("root-returned-symlink", "a.txt", b"synced");
    symlink("nowhere", rig.dir.join("link")).unwrap();
    rig.run(4);
    let holder = OwnedHolder::new("returned-symlink");
    let drive = unplug(&mut rig, &holder);
    replug(&rig, &drive);
    rig.run(16);
    assert!(!still_settling(&rig), "each later scan is planned twice");
    assert_eq!(rig.guest.content("a.txt"), Some(&b"synced"[..]));
    rig.assert_settled();
}

/// Files under a folder that cannot be read at the return: once it can, one the drive lacks and
/// one it holds an older version of are no deletion and no edit, however late that is.
#[test]
fn files_hidden_at_a_return_are_settled_when_their_folder_can_be_read() {
    let mut rig = Rig::new("root-returned-hidden");
    std::fs::create_dir(rig.dir.join("sub")).unwrap();
    for name in ["a.txt", "sub/lost.txt", "sub/older.txt", "sub/same.txt"] {
        std::fs::write(rig.dir.join(name), b"synced").unwrap();
    }
    rig.run(20);
    let holder = OwnedHolder::new("returned-hidden");
    let drive = unplug(&mut rig, &holder);
    let sub = holder.0.join("sub");
    std::fs::rename(drive.join("sub"), &sub).unwrap();
    symlink("nowhere", drive.join("sub")).unwrap();
    std::fs::remove_file(sub.join("lost.txt")).unwrap();
    std::fs::write(sub.join("older.txt"), b"before").unwrap();
    set_mtime(&sub.join("older.txt"), 1_000_000_000);
    replug(&rig, &drive);
    rig.run(60);
    assert!(still_settling(&rig));
    assert_eq!(rig.guest.files.len(), 4);
    std::fs::remove_file(rig.dir.join("sub")).unwrap();
    std::fs::rename(&sub, rig.dir.join("sub")).unwrap();
    rig.run(24);
    for (name, bytes) in [
        ("a.txt", "synced"),
        ("sub/lost.txt", "synced"),
        ("sub/same.txt", "synced"),
        ("sub/older.txt", "before"),
        ("sub/older (Windows copy).txt", "synced"),
    ] {
        assert_eq!(rig.host(name).as_deref(), Some(bytes.as_bytes()), "{name} on the Mac");
        assert_eq!(rig.guest.content(&name.replace('/', "\\")), Some(bytes.as_bytes()), "{name} in Windows");
    }
    assert_eq!(rig.guest.files.len(), 5);
    assert!(!still_settling(&rig));
    // Seen on the drive now: a later Mac deletion is one.
    std::fs::remove_file(rig.dir.join("sub/same.txt")).unwrap();
    rig.run(12);
    assert!(rig.guest.content("sub\\same.txt").is_none());
    rig.assert_settled();
}
