//! An idle share is not planned again (share_idle.rs): with FSEvents quiet and the agent
//! answering LSSAME, a poll runs neither the host pass nor the guest pass, and an edit either
//! way still lands. Debug builds also run each skipped pass on a copy of the engine and check
//! that it plans and changes nothing (ShareState::check_skipped_host_pass).

use super::*;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;

fn idle_rig(label: &str) -> (Rig, Arc<AtomicU64>) {
    let mut rig = Rig::new(label);
    let changes = Arc::new(AtomicU64::new(0));
    rig.h.share.as_mut().unwrap().host_watch = HostWatch::manual(changes.clone());
    rig.h.note_agent_ready("GUEST v3-share2 lssame", rig.now);
    (rig, changes)
}

/// Host and guest passes so far.
fn passes(rig: &Rig) -> (usize, usize) {
    let share = rig.h.share.as_ref().unwrap();
    (share.host_passes, share.guest_passes)
}

/// FSEvents reports a change; the share then settles and stays idle.
fn settle(rig: &mut Rig, changes: &AtomicU64) -> (usize, usize) {
    changes.fetch_add(1, Ordering::Release);
    rig.run(6);
    passes(rig)
}

#[test]
fn an_idle_share_is_not_planned_again_and_edits_either_way_still_land() {
    let (mut rig, changes) = idle_rig("idle");
    std::fs::write(rig.dir.join("mac.txt"), b"from the mac").unwrap();
    rig.guest.write("win.txt", b"from windows");
    rig.run(12);
    assert_eq!(rig.guest.content("mac.txt"), Some(&b"from the mac"[..]));
    assert_eq!(rig.host("win.txt").as_deref(), Some(&b"from windows"[..]));

    let idle = settle(&mut rig, &changes);
    let same = rig.guest.same_replies;
    rig.run(20);
    assert!(rig.guest.same_replies >= same + 15, "the folder was listed whole");
    assert_eq!(passes(&rig), idle, "an idle share was planned again");

    // A Windows edit: the agent lists the folder whole, and the host plans it.
    rig.guest.write("win.txt", b"windows edit");
    rig.run(4);
    assert_eq!(rig.host("win.txt").as_deref(), Some(&b"windows edit"[..]));
    // A Mac edit FSEvents reports: a new walk, planned.
    std::fs::write(rig.dir.join("mac.txt"), b"mac edit").unwrap();
    changes.fetch_add(1, Ordering::Release);
    rig.run(4);
    assert_eq!(rig.guest.content("mac.txt"), Some(&b"mac edit"[..]));

    let idle = settle(&mut rig, &changes);
    rig.run(20);
    assert_eq!(passes(&rig), idle, "the share was planned again after the edits");
    rig.assert_settled();
}

#[test]
fn a_mac_edit_after_a_windows_write_keeps_the_early_wakeup() {
    let (mut rig, changes) = idle_rig("mac-reply");
    rig.run(4);
    rig.guest.write("doc.txt", b"Windows");
    rig.h.share.as_mut().unwrap().interval = Duration::from_secs(15);
    rig.h.share.as_mut().unwrap().last_poll = None;
    rig.run(3);
    assert_eq!(rig.host("doc.txt").as_deref(), Some(&b"Windows"[..]));
    let listed = rig.h.share.as_ref().unwrap().last_poll;
    std::fs::write(rig.dir.join("doc.txt"), b"Mac reply").unwrap();
    changes.fetch_add(1, Ordering::Release);
    rig.run(3);
    assert_eq!(rig.guest.content("doc.txt"), Some(&b"Mac reply"[..]));
    assert_eq!(rig.h.share.as_ref().unwrap().last_poll, listed);
    rig.assert_settled();
}

#[test]
fn a_mac_save_sends_the_whole_batch_before_the_next_windows_listing() {
    let (mut rig, changes) = idle_rig("mac-save");
    rig.run(5);
    let start = rig.now;
    let share = rig.h.share.as_mut().unwrap();
    share.last_poll = Some(start);
    share.interval = Duration::from_secs(6);
    for name in ["one.txt", "two.txt"] {
        std::fs::write(rig.dir.join(name), name).unwrap();
    }
    rig.run(1);
    assert!(rig.guest.content("one.txt").is_none());

    changes.fetch_add(1, Ordering::Release);
    rig.run(2);
    for name in ["one.txt", "two.txt"] {
        assert_eq!(rig.guest.content(name), Some(name.as_bytes()));
    }

    // A notification without another edit must not move the Windows poll.
    changes.fetch_add(1, Ordering::Release);
    rig.guest.write("back.txt", b"Windows");
    rig.run(2);
    assert_eq!(rig.h.share.as_ref().unwrap().last_poll, Some(start));
    assert!(rig.host("back.txt").is_none());
    rig.run(2);
    assert_eq!(rig.host("back.txt").as_deref(), Some(&b"Windows"[..]));
}

#[test]
fn a_resumed_share_can_receive_windows_notices_without_a_new_ready() {
    let mut rig = Rig::new("share-resume");
    rig.run(4);
    assert!(rig.guest.same_replies > 0);
    let listed = rig.h.share.as_ref().unwrap().last_poll;
    rig.h.share.as_mut().unwrap().interval = Duration::from_secs(15);
    rig.guest.write("resumed.txt", b"new");
    rig.h.handle_service_reply("SHARECHANGED", None, None, rig.now);
    rig.run(3);
    assert_eq!(rig.host("resumed.txt").as_deref(), Some(&b"new"[..]));
    assert!(rig.h.share.as_ref().unwrap().last_poll > listed);
}

#[test]
fn a_windows_save_prompts_one_fresh_listing_only_for_a_supporting_agent() {
    let (mut rig, _) = idle_rig("windows-save");
    rig.h.note_agent_ready("WIN v3-share2 lssame lswake", rig.now);
    rig.run(4);
    let sent = rig.h.service_req_line(&ServiceReq::ShareLs, rig.now).unwrap();
    assert!(sent.ends_with(" notify\n"));
    rig.h.share.as_mut().unwrap().interval = Duration::from_secs(15);
    rig.guest.write("back.txt", b"Windows");
    for _ in 0..3 {
        rig.h.handle_service_reply("SHARECHANGED", None, None, rig.now);
    }
    rig.run(3);
    assert_eq!(rig.host("back.txt").as_deref(), Some(&b"Windows"[..]));
    let last = rig.h.share.as_ref().unwrap().last_poll;
    rig.run(3);
    assert_eq!(rig.h.share.as_ref().unwrap().last_poll, last);
    rig.h.note_agent_ready("WIN v3-share2 lssame", rig.now);
    let sent = rig.h.service_req_line(&ServiceReq::ShareLs, rig.now).unwrap();
    assert!(!sent.contains(" notify"));
}

#[test]
fn coalesce_rapid_changes_without_waiting_a_full_idle_tick() {
    let (mut rig, changes) = idle_rig("rapid-saves");
    rig.h.note_agent_ready("WIN v3-share2 lssame lswake", rig.now);
    rig.run(4);
    let share = rig.h.share.as_mut().unwrap();
    let start = rig.now;
    share.interval = Duration::from_secs(2);
    share.last_poll = Some(start);
    let count = share.begin_host_walk();
    share.host_actions_scanned = std::time::SystemTime::now();
    share.keep_host_walk(count, &[], start);
    changes.fetch_add(1, Ordering::Release);
    assert!(!share.mac_changed(start + Duration::from_millis(20)));
    assert!(share.mac_changed(start + Duration::from_millis(150)));
    share.begin_host_walk();
    share.guest_changed = true;
    share.last_listing_cost = Duration::from_millis(3);
    assert!(!share.poll_due(start + Duration::from_millis(20)));
    assert!(share.poll_due(start + Duration::from_millis(150)));
}

#[test]
fn changing_a_slow_windows_tree_does_not_issue_back_to_back_listings() {
    let (mut rig, _) = idle_rig("windows-busy");
    rig.h.note_agent_ready("WIN v3-share2 lssame lswake", rig.now);
    rig.run(3);
    let start = rig.now;
    rig.h.share.as_mut().unwrap().interval = Duration::from_secs(2);
    let line = rig.h.service_req_line(&ServiceReq::ShareLs, start).unwrap().to_owned();
    rig.h.in_flight = Some((ServiceReq::ShareLs, start));
    for reply in rig.guest.reply(&line) {
        rig.h.handle_service_reply(&reply, None, None, start + Duration::from_millis(350));
    }
    rig.h.handle_service_reply("SHARECHANGED", None, None, start + Duration::from_millis(400));
    rig.run(1);
    assert_eq!(rig.h.share.as_ref().unwrap().last_poll, Some(start));
    rig.run(1);
    assert_eq!(rig.h.share.as_ref().unwrap().last_poll, Some(rig.now));
}

#[test]
fn a_failed_write_keeps_the_kept_listing_planned_until_it_lands() {
    // As before: an LSSAME plans the GET whose write failed, on every poll.
    use std::os::unix::fs::PermissionsExt;
    let mode = |rig: &Rig, mode| std::fs::set_permissions(&rig.dir, std::fs::Permissions::from_mode(mode)).unwrap();
    let (mut rig, changes) = idle_rig("idle-retry");
    mode(&rig, 0o555);
    rig.guest.write("a.txt", b"guest");
    rig.run(12);
    let (passes_then, gets) = (passes(&rig), rig.guest.gets.len());
    rig.run(10);
    assert!(passes(&rig).1 >= passes_then.1 + 5, "a retry was skipped as idle");
    assert!(rig.guest.gets.len() >= gets + 5);
    mode(&rig, 0o755);
    rig.run(6);
    assert_eq!(rig.host("a.txt").as_deref(), Some(&b"guest"[..]));
    let idle = settle(&mut rig, &changes);
    rig.run(10);
    assert_eq!(passes(&rig), idle);
}

#[test]
fn a_new_agent_process_is_planned_from_its_whole_listing() {
    let (mut rig, changes) = idle_rig("idle-ready");
    rig.guest.write("a.txt", b"guest");
    rig.run(8);
    let idle = settle(&mut rig, &changes);
    rig.h.note_agent_ready("GUEST v3-share2 lssame", rig.now);
    rig.run(3);
    assert!(passes(&rig).1 > idle.1, "a new agent's listing was not planned");
    let idle = passes(&rig);
    rig.run(10);
    assert_eq!(passes(&rig), idle);
    assert_eq!(rig.host("a.txt").as_deref(), Some(&b"guest"[..]));
}
