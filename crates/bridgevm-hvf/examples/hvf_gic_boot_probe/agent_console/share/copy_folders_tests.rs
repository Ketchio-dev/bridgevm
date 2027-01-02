use super::*;

const EXTRA: &str = r"C:\BridgeVM Copies\자료";

fn encoded(bytes: &[u8]) -> String {
    let mut out = String::new();
    base64_encode_into(bytes, &mut out);
    out
}

#[test]
fn a_copy_with_the_same_file_name_keeps_its_own_requests_and_never_pulls() {
    let mut main = Rig::new("folders-sync");
    let source = Rig::new("folders-읽기::전용");
    std::fs::write(main.dir.join("doc"), b"shared").unwrap();
    std::fs::write(source.dir.join("doc"), b"read only").unwrap();
    main.guest.write("from Windows", b"ok");
    main.guest.write("doc", b"Windows edit");
    let pairs = serde_json::json!([
        // Foundation decomposes the generated destination as a launch argument.
        [
            source.dir,
            "C:\\BridgeVM Copies\\\u{110c}\u{1161}\u{1105}\u{116d}"
        ],
        [main.dir.join("nested"), r"C:\BridgeVM Copies\nested"],
        [main.dir.with_extension("other"), r"C:\share\자료"],
        [
            main.dir.with_extension("another"),
            r"c:\bridgevm copies\자료"
        ],
    ]);
    main.h.waiting_shares = copy_folders(main.h.share.as_ref().unwrap(), &pairs.to_string(), false);
    assert_eq!(main.h.waiting_shares.len(), 1);
    assert_eq!(main.h.share.as_ref().unwrap().notice_name("Q1/doc"), "Q1/doc");
    assert_eq!(
        main.h.waiting_shares[0].notice_name("Q1/doc"),
        format!(r"{EXTRA}\Q1\doc")
    );
    let mut copied = 0;
    let mut saw_list = false;
    for _ in 0..24 {
        main.now += Duration::from_secs(1);
        let h = &mut main.h;
        h.service_enqueue(main.now);
        let Some(req) = h.queue.pop_front() else {
            continue;
        };
        let Some(line) = h.service_req_line(&req, main.now).map(str::to_owned) else {
            continue;
        };
        let folder = h.share.as_ref().unwrap().copy_number;
        h.in_flight = Some((req, main.now));
        h.last_send = Some(main.now);
        h.service_enqueue(main.now);
        assert_eq!(
            h.share.as_ref().unwrap().copy_number,
            folder,
            "wait for the wire reply"
        );
        let replies = if folder.is_none() || line.trim() == "PING" {
            main.guest.reply(&line)
        } else if line.starts_with("LSCOPY ") {
            assert_eq!(line, format!("LSCOPY 1 {}\n", encoded(EXTRA.as_bytes())));
            h.handle_service_reply("COPYLS  2", None, None, main.now);
            assert!(h.in_flight.is_some(), "another folder's reply");
            saw_list = true;
            let private = encoded(b"private|2|0|2026-01-01T00:00:00.0000000Z\n");
            vec![format!("COPYLS {private} 1")]
        } else {
            let words: Vec<_> = line.split_whitespace().collect();
            assert_eq!(words[0], "PUT");
            assert!(saw_list);
            assert_eq!(words[1], encoded(format!(r"{EXTRA}\doc").as_bytes()));
            assert_eq!(words[2], encoded(b"read only"));
            assert_eq!(words[4..], ["0", "-"]);
            copied += 1;
            vec![format!("PUTOK {} 9", words[1])]
        };
        for reply in replies {
            h.handle_service_reply(&reply, None, None, main.now);
        }
        assert!(h.in_flight.is_none(), "unanswered {line}");
    }
    assert_eq!(copied, 1);
    assert_eq!(main.guest.content("doc"), Some(&b"shared"[..]));
    assert_eq!(main.host("doc").as_deref(), Some(&b"shared"[..]));
    assert!(!main.guest.gets.iter().any(|name| name == "doc"));
    assert_eq!(main.host("from Windows").as_deref(), Some(&b"ok"[..]));
    assert_eq!(source.host("private"), None);
    assert_eq!(source.host("from Windows"), None);
    assert_eq!(source.host("doc").as_deref(), Some(&b"read only"[..]));
}

#[test]
fn missing_folders_under_a_shared_alias_are_not_independent_copies() {
    let main = Rig::new("copy-alias-main");
    let other = Rig::new("copy-alias-other");
    let alias = other.dir.join("link");
    std::os::unix::fs::symlink(&main.dir, &alias).unwrap();
    let pairs = serde_json::json!([
        [alias.join("missing/child"), r"C:\BridgeVM Copies\overlap"],
        [other.dir.join("missing/child"), EXTRA],
    ]);
    let folders = copy_folders(main.h.share.as_ref().unwrap(), &pairs.to_string(), false);
    assert_eq!(folders.len(), 1);
    assert_eq!(folders[0].copy_number, Some(2));
}

#[test]
fn reboot_keeps_an_edit_in_windows_even_after_the_folder_changes_position() {
    let mut main = Rig::new("copy-versions");
    let source = Rig::new("copy-versions-source");
    let another = Rig::new("copy-versions-another");
    let vars = main.dir.join("vars.fd");
    let h = &mut main.h;
    let pairs = serde_json::json!([[source.dir, EXTRA]]);
    h.waiting_shares = copy_folders(h.share.as_ref().unwrap(), &pairs.to_string(), false);
    let version = 1_788_588_000_000;
    h.waiting_shares[0]
        .engine
        .put_confirmed("doc", 3, Some(version), main.now);
    h.save_copy_versions(&vars, true).unwrap();
    let pairs = serde_json::json!([
        [another.dir, r"C:\BridgeVM Copies\other"],
        [source.dir, EXTRA]
    ]);
    h.waiting_shares = copy_folders(h.share.as_ref().unwrap(), &pairs.to_string(), false);
    load_copy_versions(&vars, &mut h.waiting_shares);
    for (index, folder) in h.waiting_shares.iter_mut().enumerate() {
        let mut listing = Vec::new();
        share_sync::parse_ls_into("doc|20|0|2026-12-01T00:00:00.0000000Z\n", &mut listing).unwrap();
        assert!(folder.engine.on_guest_listing(listing).is_empty());
        assert_eq!(
            folder.engine.adopt_listed_copy("doc", b"mac", version),
            index == 1
        );
    }
}

#[test]
fn idle_copy_folders_do_not_delay_a_ready_file_by_a_tick_each() {
    let mut rig = Rig::new("folders-batch");
    let first = Rig::new("folders-first");
    let second = Rig::new("folders-second");
    rig.run(4);
    let pairs = serde_json::json!([
        [first.dir, EXTRA],
        [second.dir, r"C:\BridgeVM Copies\second"],
    ]);
    let main = rig.h.share.as_ref().unwrap();
    rig.h.waiting_shares = copy_folders(main, &pairs.to_string(), false);
    assert_eq!(rig.h.waiting_shares.len(), 2);
    for extra in &mut rig.h.waiting_shares {
        extra.last_poll = Some(rig.now);
        extra.host_watch = HostWatch::manual(Default::default());
        // Each copy has finished its initial listings and can skip an idle poll.
        for _ in 0..2 {
            assert!(extra.engine.on_guest_listing(Vec::new()).is_empty());
        }
    }

    std::fs::write(rig.dir.join("ready.txt"), b"ready").unwrap();
    rig.run(1);
    assert_eq!(rig.guest.content("ready.txt"), Some(&b"ready"[..]));
    assert!(rig.h.waiting_shares.iter().all(|s| !s.poll_due(rig.now)));
}

#[test]
fn disconnected_sources_leave_the_wire_for_other_folders() {
    let mut rig = Rig::new("copy-disconnected");
    let h = &mut rig.h;
    let share = h.share.as_mut().unwrap();
    share.copy_number = Some(1);
    share.last_poll = Some(rig.now);
    share.report_root_state(true);
    let next = rig.now + Duration::from_secs(1);
    h.request_share_listing(next);
    assert!(h.queue.is_empty());
    assert!(!h.share.as_ref().unwrap().poll_due(next));
    h.share.as_mut().unwrap().report_root_state(false);
    h.request_share_listing(next + Duration::from_secs(1));
    assert!(matches!(h.queue.pop_front(), Some(ServiceReq::ShareLs)));
}

#[test]
fn old_tools_can_keep_the_primary_share_while_a_copy_waits_for_an_update() {
    let mut rig = Rig::new("folders-older-tools");
    let source = Rig::new("folders-awaiting-update");
    std::fs::write(source.dir.join("doc"), b"not yet").unwrap();
    let pairs = serde_json::json!([[source.dir, EXTRA]]);
    let h = &mut rig.h;
    h.waiting_shares = copy_folders(h.share.as_ref().unwrap(), &pairs.to_string(), false);
    h.share.as_mut().unwrap().last_poll = Some(rig.now);
    h.last_send = Some(rig.now);
    h.service_enqueue(rig.now);
    let req = h.queue.pop_front().unwrap();
    assert!(h
        .service_req_line(&req, rig.now)
        .unwrap()
        .starts_with("LSCOPY "));
    h.in_flight = Some((req, rig.now));
    h.handle_service_reply("OUT 255 dW5rbm93bg==", None, None, rig.now);
    assert!(h.in_flight.is_none());
    assert!(h.share.as_ref().unwrap().listing_held());
    assert!(!h.enqueue_one_share_host_change(rig.now));
    h.resync_after_agent_restart("new tools", rig.now);
    let req = h.queue.pop_front().unwrap();
    assert!(h
        .service_req_line(&req, rig.now)
        .unwrap()
        .starts_with("LSCOPY "));
    h.in_flight = Some((req, rig.now));
    h.handle_service_reply("COPYLS  1", None, None, rig.now);
    assert!(!h.share.as_ref().unwrap().listing_held());
    rig.now += Duration::from_secs(1);
    h.service_enqueue(rig.now);
    assert_eq!(h.share.as_ref().unwrap().guest_dir, ROOT);
    assert!(matches!(h.queue.front(), Some(ServiceReq::ShareLs)));
}
