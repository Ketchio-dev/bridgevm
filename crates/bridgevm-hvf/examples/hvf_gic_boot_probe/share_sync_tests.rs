//! Share sync planning: guest listings, host scans, conflicts and skips.

use super::*;
#[path = "share_name_limit_tests.rs"]
mod name_limit_tests;
#[path = "share_listing_limit_tests.rs"]
mod listing_limit_tests;
#[path = "share_listing_schema_tests.rs"]
mod listing_schema;

fn ls_file(name: &str, size: u64, mtime: &str) -> LsEntry {
    LsEntry {
        name: name.into(),
        size,
        is_dir: false,
        mtime: mtime.into(),
    }
}

fn host_file(name: &str, size: u64, mtime_ms: u128) -> HostFile {
    HostFile {
        name: name.into(),
        size,
        mtime_ms,
    }
}

#[test]
fn recovery_guard_ends_when_fetched_bytes_are_already_synced() {
    let mut sync = ShareSync::new(512);
    sync.on_guest_file("doc".into(), b"same".to_vec(), Some("old"));
    sync.note_host_stat("doc", 1);
    sync.guest_changed.insert("doc".into(), HostFileStat { size: 4, mtime_ms: 1 });
    sync.recovery_copies.insert("doc".into(), GuestFileStat { size: 4, mtime: "new".into() });
    assert!(matches!(sync.on_guest_file("doc".into(), b"same".to_vec(), Some("new")), GuestFileOutcome::AlreadySynced));
    assert!(!sync.recovery_copy("doc"), "AlreadySynced left recovery guard behind");
}

#[test]
fn recovery_guard_leaves_when_guest_name_disappears() {
    let mut sync = ShareSync::new(512);
    sync.guest_changed.insert("doc".into(), HostFileStat { size: 4, mtime_ms: 1 });
    sync.recovery_copies.insert("doc".into(), GuestFileStat { size: 7, mtime: "first".into() });
    sync.on_guest_listing(Vec::new());
    assert!(!sync.recovery_copy("doc"));
    assert!(!sync.guest_copy_preferred("doc"));
}

#[test]
fn recovery_guard_applies_only_to_the_first_listed_version() {
    let mut sync = ShareSync::new(512);
    sync.set_previous_unclean(true);
    sync.load_synced(HashMap::from([("doc".into(), share_synced::SyncedFile { last: share_synced::SyncedVersion { size: 4, mtime_ms: 1 }, prev: None, mac_mtime_ms: None })]), HashSet::new());
    sync.on_host_scan(vec![host_file("doc", 4, 1)]);
    sync.on_guest_listing(vec![ls_file("doc", 7, "2026-01-01T00:00:01Z")]);
    assert!(sync.recovery_copy("doc"));
    sync.on_guest_file("doc".into(), b"damaged".to_vec(), None);
    sync.on_host_write_error("doc", true); // terminal refusal for that version
    sync.on_guest_listing(vec![ls_file("doc", 7, "2026-01-01T00:00:01Z")]);
    assert!(sync.recovery_copy("doc"), "same refused version must never overwrite Mac");
    sync.on_guest_listing(vec![ls_file("doc", 9, "2026-01-01T00:00:02Z")]);
    assert!(!sync.recovery_copy("doc"), "later guest version inherited recovery guard");
}

#[test]
fn parse_ls_handles_lines_empty_pipe_names_and_normalizes_guest_rels() {
    assert!(parse_ls("").is_empty());
    let entries = parse_ls(
        "a.txt|3|0|2026-01-01T00:00:00.0000000Z\n\
         sub\\dir|0|1|2026-01-01T00:00:01.0000000Z\n\
         sub\\odd|name.txt|4|0|2026-01-01T00:00:02.0000000Z\n",
    );
    assert_eq!(entries.len(), 3);
    assert_eq!(entries[0].name, "a.txt");
    assert_eq!(entries[0].size, 3);
    assert!(!entries[0].is_dir);
    assert_eq!(entries[1].name, "sub/dir");
    assert!(entries[1].is_dir);
    assert_eq!(entries[2].name, "sub/odd|name.txt");
}

#[test]
fn guest_reparse_subtree_is_unseen_until_an_ordinary_directory_returns() {
    let mut sync = ShareSync::new(512);
    sync.on_guest_file("folder/a.txt".into(), b"old".to_vec(), Some("g1"));
    sync.note_host_stat("folder/a.txt", 10);
    let junction = "FOLDER|1|1|2026-01-01T00:00:00.0000000Z\n";
    assert_eq!(sync.on_guest_listing(parse_ls(junction)), vec![]);
    assert_eq!(sync.on_host_scan(vec![host_file("folder/a.txt", 4, 20), host_file("folder/new.txt", 1, 20)]), vec![]);
    assert!(sync.on_host_file("folder/new.txt".into(), b"x".to_vec(), 20).is_none());
    assert!(!sync.on_host_push_streamed("folder/new.txt"));
    assert_eq!(sync.on_host_scan(Vec::new()), vec![]);
    // Even contradictory rows below an unseen directory must not be fetched.
    assert_eq!(sync.on_guest_listing(parse_ls(&format!("{junction}folder\\a.txt|4|0|g2\n"))), vec![]);
    assert_eq!(sync.on_guest_listing(parse_ls("folder|0|1|d1\nfolder\\a.txt|4|0|g2\n")), vec![SyncAction::Get { name: "folder/a.txt".into() }]);
    assert_eq!(sync.on_host_scan(vec![host_file("folder/new.txt", 1, 20)]), vec![SyncAction::Get { name: "folder/new.txt".into() }]);
}

#[test]
fn rel_path_helpers_round_trip_guest_and_host_forms() {
    assert_eq!(
        from_guest_rel("sub\\dir\\file.txt").as_deref(),
        Some("sub/dir/file.txt")
    );
    assert_eq!(to_guest_rel("sub/dir/file.txt"), "sub\\dir\\file.txt");
    let mut prefixed = String::from("C:\\share\\");
    append_guest_rel_into("./sub//./dir\\file.txt", &mut prefixed);
    assert_eq!(prefixed, "C:\\share\\sub\\dir\\file.txt");
    assert_eq!(
        from_guest_rel(&to_guest_rel("sub/dir/file.txt")).as_deref(),
        Some("sub/dir/file.txt")
    );
    assert_eq!(normalize_rel("./sub//./dir\\file.txt"), "sub/dir/file.txt");
    assert_eq!(to_guest_rel("./sub//./dir\\file.txt"), "sub\\dir\\file.txt");
}

#[test]
fn guest_listing_entries_cannot_name_paths_outside_the_share() {
    let entries = parse_ls(
        "..\\escaped.txt|3|0|2026-01-01T00:00:00.0000000Z\n\
         sub\\..\\..\\x|3|0|2026-01-01T00:00:00.0000000Z\n\
         ../up|0|1|2026-01-01T00:00:00.0000000Z\n\
         \\\\abs\\..ok.txt|3|0|2026-01-01T00:00:00.0000000Z\n",
    );
    let names: Vec<&str> = entries.iter().map(|entry| entry.name.as_str()).collect();
    assert_eq!(names, ["abs/..ok.txt"]);

    let mut sync = ShareSync::new(1024);
    let actions = sync.on_guest_listing_normalized(parse_ls(
        "..\\escaped.txt|3|0|2026-01-01T00:00:00.0000000Z\n",
    ));
    assert!(actions.is_empty());
}

#[test]
fn fnv1a_known_vectors() {
    assert_eq!(fnv1a64(b""), 0xcbf29ce484222325);
    assert_eq!(fnv1a64(b"a"), 0xaf63dc4c8601ec8c);
}

#[test]
fn host_guest_round_trip_does_not_ping_pong() {
    let mut sync = ShareSync::new(512);
    assert_eq!(
        sync.on_host_scan(vec![host_file("sub/x.txt", 5, 10)]),
        vec![SyncAction::Get {
            name: "sub/x.txt".into()
        }]
    );
    let push = sync
        .on_host_file("sub/x.txt".into(), b"hello".to_vec(), 10)
        .expect("host edit pushes guest");
    sync.on_put_ok("sub/x.txt".into(), push.bytes.len() as u64, push.hash);

    let actions = sync.on_guest_listing(vec![ls_file("sub\\x.txt", 5, "guest-1")]);
    assert!(actions.is_empty(), "PUT landing mtime is only stamped");
    assert!(sync
        .on_guest_listing(vec![ls_file("sub\\x.txt", 5, "guest-1")])
        .is_empty());

    assert_eq!(
        sync.on_guest_listing(vec![ls_file("sub\\x.txt", 6, "guest-2")]),
        vec![SyncAction::Get {
            name: "sub/x.txt".into()
        }]
    );
    match sync.on_guest_file("sub\\x.txt".into(), b"world!".to_vec(), None) {
        GuestFileOutcome::WriteHost(bytes) => assert_eq!(bytes, b"world!"),
        other => panic!("guest edit must write host, not {other:?}"),
    }
    sync.note_host_stat("sub/x.txt", 20);
    assert!(sync
        .on_host_file("sub/x.txt".into(), b"world!".to_vec(), 20)
        .is_none());
}

#[test]
fn timed_put_stamp_requires_exact_guest_ticks() {
    for (stamp, fetch) in [
        ("2026-11-08T00:05:12.1230000Z", false),
        ("2026-11-08T00:05:12.1230001Z", true),
        ("2026-11-08T00:05:13.1230000Z", true),
    ] {
        let mut sync = ShareSync::new(1);
        sync.on_put_ok_with_mtime("a.txt".into(), 3, fnv1a64(b"old"), Some(1_794_096_312_123));
        assert_eq!(sync.synced_guest_stat("a.txt"), Some((3, "2026-11-08T00:05:12.1230000Z")));
        let actions = sync.on_guest_listing(vec![ls_file("a.txt", 3, stamp)]);
        assert_eq!(actions, if fetch { vec![SyncAction::Get { name: "a.txt".into() }] } else { vec![] }, "{stamp}");
        if !fetch { assert!(sync.on_guest_listing(vec![ls_file("a.txt", 3, stamp)]).is_empty()); }
    }
}

#[test]
fn guest_size_change_with_restored_time_is_fetched_once() {
    let mut sync = ShareSync::new(1);
    sync.on_guest_file("a.txt".into(), b"old".to_vec(), Some("g1"));
    sync.note_host_stat("a.txt", 10);
    assert_eq!(sync.on_guest_listing(vec![ls_file("a.txt", 4, "g1")]), vec![SyncAction::Get { name: "a.txt".into() }]);
    assert_eq!(sync.on_guest_file("a.txt".into(), b"new!".to_vec(), None), GuestFileOutcome::WriteHost(b"new!".to_vec()));
    sync.note_host_stat("a.txt", 10);
    assert!(sync.on_guest_listing(vec![ls_file("a.txt", 4, "g1")]).is_empty());
    assert!(sync.on_host_scan(vec![host_file("a.txt", 4, 10)]).is_empty());
    // An over-limit replacement is skipped, not fetched, without corrupting the record.
    assert_eq!(sync.on_guest_listing(vec![ls_file("a.txt", 2048, "g1")]), vec![SyncAction::Skip { name: "a.txt".into(), reason: SkipReason::TooLarge { size: 2048, limit: 1024 } }]);
    assert!(sync.on_guest_listing(vec![ls_file("a.txt", 2048, "g1")]).is_empty());
    assert!(sync.on_guest_listing(vec![ls_file("a.txt", 4, "g1")]).is_empty());
    // The listing may show a half-written PUT: existing in-flight protection wins.
    sync.set_puts_under_way(["a.txt".into()]);
    assert!(sync.on_guest_listing(vec![ls_file("a.txt", 2, "g1")]).is_empty());
}

#[test]
fn guest_oversize_skips_are_deduped_by_name_mtime_kind_and_dirs_are_ignored() {
    let mut sync = ShareSync::new(1);
    let entries = vec![
        ls_file("big.bin", 2048, "m1"),
        LsEntry {
            name: "sub".into(),
            size: 0,
            is_dir: true,
            mtime: "d1".into(),
        },
    ];
    assert_eq!(
        sync.on_guest_listing(entries.clone()),
        vec![SyncAction::Skip {
            name: "big.bin".into(),
            reason: SkipReason::TooLarge { size: 2048, limit: 1024 },
        }]
    );
    assert!(sync.on_guest_listing(entries).is_empty());
    assert_eq!(
        sync.on_guest_listing(vec![ls_file("big.bin", 2048, "m2")]),
        vec![SyncAction::Skip {
            name: "big.bin".into(),
            reason: SkipReason::TooLarge { size: 2048, limit: 1024 },
        }]
    );
}

#[test]
fn recursive_host_scan_detects_nested_changes() {
    let mut sync = ShareSync::new(512);
    assert_eq!(
        sync.on_host_scan(vec![host_file("sub/dir/a.txt", 1, 10)]),
        vec![SyncAction::Get {
            name: "sub/dir/a.txt".into()
        }]
    );
    let push = sync
        .on_host_file("sub/dir/a.txt".into(), b"a".to_vec(), 10)
        .unwrap();
    sync.on_put_ok("sub/dir/a.txt".into(), 1, push.hash);
    sync.on_guest_listing(vec![ls_file("sub\\dir\\a.txt", 1, "g1")]);
    sync.note_host_stat("sub/dir/a.txt", 10);
    assert!(sync
        .on_host_scan(vec![host_file("sub/dir/a.txt", 1, 10)])
        .is_empty());
    assert_eq!(
        sync.on_host_scan(vec![host_file("sub/dir/a.txt", 2, 11)]),
        vec![SyncAction::Get {
            name: "sub/dir/a.txt".into()
        }]
    );
}

#[test]
fn tombstone_lifecycle_host_delete_then_confirm_removes_record() {
    let mut sync = ShareSync::new(512);
    let push = sync
        .on_host_file("gone.txt".into(), b"gone".to_vec(), 10)
        .unwrap();
    sync.on_put_ok("gone.txt".into(), 4, push.hash);
    sync.on_guest_listing(vec![ls_file("gone.txt", 4, "g1")]);
    sync.note_host_stat("gone.txt", 10);

    assert_eq!(
        sync.on_host_scan(Vec::new()),
        vec![SyncAction::DeleteGuest {
            name: "gone.txt".into()
        }]
    );
    sync.on_guest_deleted("gone.txt");
    assert_eq!(
        sync.on_guest_listing(vec![ls_file("gone.txt", 4, "g1")]),
        vec![SyncAction::Get {
            name: "gone.txt".into()
        }]
    );
}

#[test]
fn tombstone_lifecycle_guest_delete_then_confirm_removes_record() {
    let mut sync = ShareSync::new(512);
    let push = sync
        .on_host_file("gone.txt".into(), b"gone".to_vec(), 10)
        .unwrap();
    sync.on_put_ok("gone.txt".into(), 4, push.hash);
    sync.on_guest_listing(vec![ls_file("gone.txt", 4, "g1")]);
    sync.note_host_stat("gone.txt", 10);

    assert_eq!(
        sync.on_guest_listing(Vec::new()),
        vec![SyncAction::DeleteHost {
            name: "gone.txt".into()
        }]
    );
    sync.on_host_deleted("gone.txt");
    assert_eq!(
        sync.on_host_scan(vec![host_file("gone.txt", 4, 10)]),
        vec![SyncAction::Get {
            name: "gone.txt".into()
        }]
    );
}

#[test]
fn never_recorded_path_absence_never_deletes() {
    let mut sync = ShareSync::new(512);
    assert!(sync.on_host_scan(Vec::new()).is_empty());
    assert!(sync.on_guest_listing(Vec::new()).is_empty());
}

#[test]
fn listing_scratch_tables_reuse_capacity() {
    let mut sync = ShareSync::new(512);

    let _ = sync.on_guest_listing(vec![
        ls_file("a.txt", 1, "g1"),
        LsEntry {
            name: "dir".into(),
            size: 0,
            is_dir: true,
            mtime: "d1".into(),
        },
    ]);
    let guest_present_capacity = sync.present_scratch.capacity();
    let guest_entries_capacity = sync.guest_file_entries_scratch.capacity();
    assert!(guest_present_capacity > 0);
    assert!(guest_entries_capacity > 0);

    let _ = sync.on_guest_listing(Vec::new());
    assert_eq!(sync.present_scratch.capacity(), guest_present_capacity);
    assert_eq!(
        sync.guest_file_entries_scratch.capacity(),
        guest_entries_capacity
    );

    let _ = sync.on_host_scan_normalized(vec![host_file("b.txt", 1, 10)]);
    let host_files_capacity = sync.host_files_scratch.capacity();
    assert!(host_files_capacity > 0);

    let _ = sync.on_host_scan_normalized(Vec::new());
    assert_eq!(sync.host_files_scratch.capacity(), host_files_capacity);
}

#[test]
fn modification_wins_when_host_deleted_but_guest_changed() {
    let mut sync = ShareSync::new(512);
    let push = sync
        .on_host_file("race.txt".into(), b"old".to_vec(), 10)
        .unwrap();
    sync.on_put_ok("race.txt".into(), 3, push.hash);
    sync.on_guest_listing(vec![ls_file("race.txt", 3, "g1")]);
    sync.note_host_stat("race.txt", 10);

    assert_eq!(
        sync.on_guest_listing(vec![ls_file("race.txt", 4, "g2")]),
        vec![SyncAction::Get {
            name: "race.txt".into()
        }]
    );
}

#[test]
fn modification_wins_when_guest_deleted_but_host_changed() {
    let mut sync = ShareSync::new(512);
    let push = sync
        .on_host_file("race.txt".into(), b"old".to_vec(), 10)
        .unwrap();
    sync.on_put_ok("race.txt".into(), 3, push.hash);
    sync.on_guest_listing(vec![ls_file("race.txt", 3, "g1")]);
    sync.note_host_stat("race.txt", 10);

    assert_eq!(
        sync.on_host_scan(vec![host_file("race.txt", 4, 11)]),
        vec![SyncAction::Get {
            name: "race.txt".into()
        }]
    );
    assert!(sync.on_guest_listing(Vec::new()).is_empty());
}

#[test]
fn guest_skip_memory_holds_only_the_current_listing() {
    let mut sync = ShareSync::new(1);
    let listing = |mtime: &str| -> Vec<LsEntry> {
        (0..64)
            .map(|i| ls_file(&format!("big{i}.bin"), 4096, mtime))
            .collect()
    };
    for round in 0..8 {
        let actions = sync.on_guest_listing(listing(&format!("m{round}")));
        assert_eq!(actions.len(), 64, "each new oversized version is reported once");
    }
    assert_eq!(sync.guest_skip_seen.len(), 64);
    assert!(sync.on_guest_listing(listing("m7")).is_empty());

    assert!(sync.on_guest_listing(Vec::new()).is_empty());
    assert!(sync.guest_skip_seen.is_empty());
}

#[test]
fn a_streamed_put_names_no_version_over_a_windows_file_that_was_not_copied() {
    let mut sync = ShareSync::new(64);
    assert_eq!(sync.on_guest_listing(vec![ls_file("deck.txt", 3, "g1")]).len(), 1);
    // Its GET failed: no record. A large Mac file takes the name.
    assert_eq!(sync.on_host_scan(vec![host_file("deck.txt", 9, 10)]).len(), 1);
    assert!(sync.on_host_push_streamed("deck.txt"));
    assert!(sync.put_expects_absent("deck.txt"));
}

/// A drive that keeps file times to 10 ms (exFAT) or 2 s (FAT): a file copied from Windows at
/// `.123`, then a crash.
#[test]
fn a_rounded_mac_time_is_not_an_edit_after_a_crash() {
    let (first, second, later) =
        ("2026-11-08T00:05:12.1234567Z", "2026-11-08T00:06:13.1234567Z", "2026-11-08T00:07:14.1234567Z");
    let ms = |time: &str| share_mtime::guest_mtime_ms(time).unwrap();
    for step in [10, 2_000] {
        let mac = ms(second) / step * step;
        let mut sync = ShareSync::new(64);
        for time in [first, second] {
            assert_eq!(sync.on_guest_listing(vec![ls_file("a.jpg", 3, time)]).len(), 1);
            let bytes = time.as_bytes()[17..20].to_vec();
            assert!(matches!(sync.on_guest_file("a.jpg".into(), bytes, None), GuestFileOutcome::WriteHost(_)));
            sync.on_host_write_succeeded("a.jpg", Some(ms(time) / step * step));
        }
        let saved = sync.synced.clone();
        // The next start's scan and first listing: the actions of the scan and what the listing kept.
        let restart = |host: HostFile, guest: LsEntry| {
            let mut next = ShareSync::new(64);
            next.set_previous_unclean(true);
            next.load_synced(saved.clone(), HashSet::new());
            next.on_host_scan(vec![host]);
            next.on_guest_listing(vec![guest]);
            next
        };
        let mut same = restart(host_file("a.jpg", 3, mac), ls_file("a.jpg", 3, second));
        assert!(!same.recovery_copy("a.jpg"), "an unchanged file is duplicated, step {step}");
        assert!(same.adopt_listed_version("a.jpg", 3, mac, || None), "an unchanged file is sent again, step {step}");
        // Windows back at the version before, still known as such.
        let back = restart(host_file("a.jpg", 3, mac), ls_file("a.jpg", 3, first));
        assert!(!back.recovery_copy("a.jpg"), "step {step}");
        // Real edits: Windows' is kept beside, the Mac's is sent with Windows' unchanged file under it.
        assert!(restart(host_file("a.jpg", 3, mac), ls_file("a.jpg", 3, later)).recovery_copy("a.jpg"));
        let mut edited = restart(host_file("a.jpg", 3, mac + step), ls_file("a.jpg", 3, second));
        assert!(!edited.recovery_copy("a.jpg"));
        assert!(!edited.adopt_listed_version("a.jpg", 3, mac + step, || None));
        assert!(edited.on_host_push_streamed("a.jpg"));
    }
}
