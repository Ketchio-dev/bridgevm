use super::*;

fn state_path(vars: &Path) -> PathBuf { PathBuf::from(format!("{}.share-sync", vars.display())) }

#[test]
fn ordinary_fetch_stage_failure_mark_loses_windows_edit_after_kill() {
    use crate::agent_console::share::host_destination::TEMPORARY_FAULT;
    let (mut rig, vars) = synced_from_guest("ordinary-failed-mark", now_ms()-2*HOUR_MS, true);
    settle(&mut rig);
    new_session(&mut rig, Some(&vars)); // previous stop was clean
    assert!(!rig.h.share.as_ref().unwrap().sync_file.as_ref().unwrap().previous_unclean);
    rig.guest.write("doc.bin", b"only Windows edit");
    rig.guest.stamps.insert("DOC.BIN".into(), now_ms());
    let gets = rig.guest.gets.len();
    TEMPORARY_FAULT.with(|f| f.set(Some(libc::ENOSPC)));
    for _ in 0..16 { rig.run(1); if rig.guest.gets.len()>gets { break; } }
    TEMPORARY_FAULT.with(|f| f.set(None));
    assert!(rig.guest.gets.len()>gets, "ordinary edit was not fetched");
    assert!(!rig.h.share.as_ref().unwrap().engine.recovery_copy("doc.bin"));
    assert_eq!(rig.host("doc.bin").as_deref(), Some(&b"old version"[..]));
    assert_eq!(rig.guest.content("doc.bin"), Some(&b"only Windows edit"[..]));
    let paths = [".share-sync", ".share-sync-puts"].map(|s| PathBuf::from(format!("{}{s}",vars.display())));
    let disk = paths.each_ref().map(|p| std::fs::read(p).ok());
    println!("SINGLE_FAILURE_DISK_MARK={}", disk[1].as_ref().is_some_and(|b| String::from_utf8_lossy(b).contains("mark ")));
    rig.h.share = None;
    for (p, bytes) in paths.iter().zip(disk) {
        if let Some(bytes)=bytes { std::fs::write(p,bytes).unwrap(); } else { let _=std::fs::remove_file(p); }
    }
    new_session(&mut rig,Some(&vars));
    rig.run(24);
    assert!(rig.guest.content("doc.bin")==Some(&b"only Windows edit"[..])
        || rig.host("doc.bin").as_deref()==Some(&b"only Windows edit"[..])
        || rig.host("doc (Windows copy).bin").as_deref()==Some(&b"only Windows edit"[..]),
        "single-range Windows edit overwritten after failed publication and restart");
}

/// #643: the fetched copy is marked on disk, then its rename fails (or the VM dies before it):
/// the Mac never received the Windows edit, but the next session finds the name marked.
fn rename_failure_after_mark_then(clean: bool) {
    use crate::agent_console::share::host_destination::RENAME_FAULT;
    let label = if clean { "rename-failed-clean" } else { "rename-failed-kill" };
    let (mut rig, vars) = synced_from_guest(label, now_ms()-2*HOUR_MS, true);
    settle(&mut rig);
    new_session(&mut rig, Some(&vars));
    rig.guest.write("doc.bin", b"only Windows edit");
    rig.guest.stamps.insert("DOC.BIN".into(), now_ms());
    let gets = rig.guest.gets.len();
    RENAME_FAULT.with(|f| f.set(Some(libc::EIO)));
    for _ in 0..16 { rig.run(1); if rig.guest.gets.len()>gets { break; } }
    RENAME_FAULT.with(|f| f.set(None));
    assert!(rig.guest.gets.len()>gets, "ordinary edit was not fetched");
    assert_eq!(rig.host("doc.bin").as_deref(), Some(&b"old version"[..]));
    let paths = [".share-sync", ".share-sync-puts"].map(|s| PathBuf::from(format!("{}{s}",vars.display())));
    if clean {
        let share = rig.h.share.as_mut().unwrap();
        share.sync_file.as_mut().unwrap().finish_clean(&mut share.engine);
    }
    let disk = paths.each_ref().map(|p| std::fs::read(p).ok());
    assert!(disk.iter().flatten().any(|b| String::from_utf8_lossy(b).contains("mark ")) || clean, "no mark on disk before the failed rename");
    rig.h.share = None;
    for (p, bytes) in paths.iter().zip(disk) {
        if let Some(bytes)=bytes { std::fs::write(p,bytes).unwrap(); } else { let _=std::fs::remove_file(p); }
    }
    new_session(&mut rig, Some(&vars));
    rig.run(24);
    let kept = |name: &str| rig.host(name).as_deref()==Some(&b"only Windows edit"[..]);
    assert!(rig.guest.content("doc.bin")==Some(&b"only Windows edit"[..]) || kept("doc.bin") || kept("doc (Windows copy).bin"),
        "clean={clean}: Windows edit overwritten after a failed rename and restart");
}

#[test]
fn ordinary_fetch_rename_failure_then_kill_keeps_windows_edit() { rename_failure_after_mark_then(false); }

#[test]
fn ordinary_fetch_rename_failure_then_clean_stop_keeps_windows_edit() { rename_failure_after_mark_then(true); }

#[test]
fn ordinary_stage_failure_then_clean_stop_fetches_windows_edit_on_restart() {
    use crate::agent_console::share::host_destination::TEMPORARY_FAULT;
    let (mut rig, vars)=synced_from_guest("ordinary-full-clean-stop",now_ms()-2*HOUR_MS,true);
    settle(&mut rig);new_session(&mut rig,Some(&vars));
    rig.guest.write("doc.bin",b"Windows edit while Mac full");
    rig.guest.stamps.insert("DOC.BIN".into(),now_ms());
    let gets=rig.guest.gets.len();
    TEMPORARY_FAULT.with(|f| f.set(Some(libc::ENOSPC)));
    for _ in 0..16 { rig.run(1);if rig.guest.gets.len()>gets { break; } }
    TEMPORARY_FAULT.with(|f| f.set(None));
    assert!(rig.guest.gets.len()>gets);
    assert_eq!(rig.host("doc.bin").as_deref(),Some(&b"old version"[..]));
    new_session(&mut rig,Some(&vars)); // observed clean finish, not a simulated kill
    rig.run(24);
    assert_eq!(rig.host("doc.bin").as_deref(),Some(&b"Windows edit while Mac full"[..]),"clean restart replaced Windows edit after staging failed");
    assert_eq!(rig.guest.content("doc.bin"),Some(&b"Windows edit while Mac full"[..]));
    assert!(rig.host("doc (Windows copy).bin").is_none());
}

#[test]
fn missing_state_is_unclean_before_any_mutation() {
    let rig=Rig::new("missing-state");let vars=vars(&rig);
    let (file,_,_,error)=sync_file::SyncStateFile::open(&vars,&rig.dir,ROOT);
    assert!(error.is_none());assert!(file.previous_unclean);
    assert!(std::fs::read_to_string(state_path(&vars)).unwrap().contains("session unclean"));
}

#[test]
fn kill_without_finish_keeps_unclean() {
    let rig=Rig::new("kill-no-finish");let vars=vars(&rig);
    let (file,_,_,_)=sync_file::SyncStateFile::open(&vars,&rig.dir,ROOT);drop(file);
    let (file,_,_,_)=sync_file::SyncStateFile::open(&vars,&rig.dir,ROOT);assert!(file.previous_unclean);
}

#[test]
fn a_state_is_taken_only_for_the_windows_folder_it_was_kept_for() {
    let (mut rig,vars)=synced_from_guest("guest-folder-key",now_ms()-2*HOUR_MS,true);settle(&mut rig);rig.h.share=None;
    // Written before the key named the Windows folder: "root <Mac folder>" only.
    for suffix in bridgevm_hvf::snapshot_pair::SHARE_STATE_SUFFIXES {
        let path=PathBuf::from(format!("{}{suffix}",vars.display()));
        let Ok(text)=std::fs::read_to_string(&path) else { continue };
        let text=text.lines().map(|l| if l.starts_with("root ") { l.rsplit_once(' ').unwrap().0 } else { l }).collect::<Vec<_>>().join("\n")+"\n";
        std::fs::write(&path,text).unwrap();
    }
    let (file,files,_,_)=sync_file::SyncStateFile::open(&vars,&rig.dir,ROOT);drop(file);
    assert!(files.contains_key("doc.bin"),"an older state is still taken");
    let (file,files,_,_)=sync_file::SyncStateFile::open(&vars,&rig.dir,&ROOT.to_uppercase());drop(file);
    assert!(files.contains_key("doc.bin"),"Windows paths ignore case");
    // Another Windows folder's doc.bin is not an edit of the synced one, to copy over the Mac's.
    let (_,files,_,_)=sync_file::SyncStateFile::open(&vars,&rig.dir,"C:\\Users\\me\\Documents");
    assert!(files.is_empty(),"a state for another Windows folder was taken");
}

#[test]
fn clean_end_reopens_unclean_before_a_new_boot_can_mutate() {
    let rig=Rig::new("clean-reboot");let vars=vars(&rig);
    let (mut file,_,_,_)=sync_file::SyncStateFile::open(&vars,&rig.dir,ROOT);
    let mut engine=ShareSync::new(512);
    engine.on_guest_listing(Vec::new()); // a clean stop must have examined the unclean state
    file.finish_clean(&mut engine);
    assert!(std::fs::read_to_string(state_path(&vars)).unwrap().contains("session clean"));
    let (file,_,_,_)=sync_file::SyncStateFile::open(&vars,&rig.dir,ROOT);
    assert!(!file.previous_unclean);
    assert!(std::fs::read_to_string(state_path(&vars)).unwrap().contains("session unclean"));
}

#[test]
fn agent_restart_does_not_clear_unclean() {
    let mut rig=Rig::new("restart-state");let vars=vars(&rig);new_session(&mut rig,Some(&vars));
    rig.h.resync_after_agent_restart("GUEST v3-share2",rig.now);
    assert!(std::fs::read_to_string(state_path(&vars)).unwrap().contains("session unclean"));
}

#[test]
fn share_drop_does_not_clear_unclean() {
    let mut rig=Rig::new("drop-state");let vars=vars(&rig);new_session(&mut rig,Some(&vars));rig.h.share=None;
    assert!(std::fs::read_to_string(state_path(&vars)).unwrap().contains("session unclean"));
}

#[test]
fn clean_finish_joins_latest_versions_and_keeps_other_thread_marks() {
    let rig=Rig::new("finish-marks");let vars=vars(&rig);
    let (mut file,_,_,_)=sync_file::SyncStateFile::open(&vars,&rig.dir,ROOT);
    let mut engine=ShareSync::new(512);
    engine.on_guest_listing(Vec::new());
    engine.on_guest_file("latest".into(),b"latest bytes".to_vec(),Some("g"));
    engine.on_host_write_succeeded("latest",Some(123));
    let marks=file.marks();
    std::thread::spawn(move || sync_file::mark(&marks,["live-put"]).unwrap()).join().unwrap();
    file.finish_clean(&mut engine);
    file.finish(&mut engine); // ShareState's eventual Drop must not undo the joined write.
    let (file,files,marks,_)=sync_file::SyncStateFile::open(&vars,&rig.dir,ROOT);
    assert!(!file.previous_unclean);assert_eq!(files["latest"].last.size,12);assert!(marks.contains("live-put"));
}

#[test]
fn unclean_stop_without_applied_listing_must_not_launder_recovery() {
    let (mut rig,vars)=synced_from_guest("unclean-no-listing",now_ms()-2*HOUR_MS,true);
    settle(&mut rig);rig.h.share=None;new_session(&mut rig,Some(&vars));
    // Agent never connects: SYSTEM_OFF occurs without running the share service.
    let share=rig.h.share.as_mut().unwrap();
    share.sync_file.as_mut().unwrap().finish_clean(&mut share.engine);
    rig.h.share=None;
    rig.guest.write("doc.bin",b"damaged Windows after original crash");
    rig.guest.stamps.insert("DOC.BIN".into(),now_ms());
    new_session(&mut rig,Some(&vars));rig.run(24);
    assert_eq!(rig.host("doc.bin").as_deref(),Some(&b"old version"[..]),"Mac replaced after clean stop without an applied listing");
    assert_eq!(rig.host("doc (Windows copy).bin").as_deref(),Some(&b"damaged Windows after original crash"[..]));
    assert_eq!(rig.guest.content("doc.bin"),Some(&b"old version"[..]));
}

#[test]
fn unclean_rejected_listings_do_not_allow_clean_finish() {
    for failure in ["failed","malformed","too-large"] {
        let (mut rig,vars)=synced_from_guest(&format!("unclean-listing-{failure}"),now_ms()-2*HOUR_MS,true);
        settle(&mut rig);rig.h.share=None;new_session(&mut rig,Some(&vars));
        rig.h.in_flight=Some((ServiceReq::ShareLs,rig.now));
        match failure {
            "failed"=>rig.h.handle_service_reply("ERR LS denied",None,None,rig.now),
            "malformed"=>rig.h.handle_service_reply("LSOK !!!",None,None,rig.now),
            _=>rig.h.share_listing_line_too_long(),
        }
        let share=rig.h.share.as_mut().unwrap();
        share.sync_file.as_mut().unwrap().finish_clean(&mut share.engine);
        assert!(std::fs::read_to_string(state_path(&vars)).unwrap().contains("session unclean"),"{failure} listing cleared uncertainty");
    }
}

#[test]
fn applied_listing_without_recovery_allows_clean_finish_including_empty_folder() {
    for empty in [false,true] {
        let (mut rig,vars)=synced_from_guest(if empty { "unclean-empty-list" } else { "unclean-same-list" },now_ms()-2*HOUR_MS,true);
        settle(&mut rig);rig.h.share=None;new_session(&mut rig,Some(&vars));
        rig.h.in_flight=Some((ServiceReq::ShareLs,rig.now));
        let listing=if empty { String::new() } else { format!("doc.bin|11|0|{}\n",super::super::dotnet_time(std::fs::metadata(rig.dir.join("doc.bin")).unwrap().modified().unwrap().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis())) };
        rig.h.handle_service_reply(&format!("LSOK {}",base64_encode(listing.as_bytes())),None,None,rig.now);
        let share=rig.h.share.as_mut().unwrap();
        assert!(!share.engine.recovery_pending());
        share.sync_file.as_mut().unwrap().finish_clean(&mut share.engine);
        assert!(std::fs::read_to_string(state_path(&vars)).unwrap().contains("session clean"),"applied empty={empty} listing did not allow clean end");
    }
}

#[test]
fn clean_start_can_finish_clean_without_a_listing() {
    let (mut rig,vars)=synced_from_guest("clean-no-listing",now_ms()-2*HOUR_MS,true);
    settle(&mut rig);new_session(&mut rig,Some(&vars));
    let share=rig.h.share.as_mut().unwrap();
    assert!(!share.sync_file.as_ref().unwrap().previous_unclean);
    share.sync_file.as_mut().unwrap().finish_clean(&mut share.engine);
    assert!(std::fs::read_to_string(state_path(&vars)).unwrap().contains("session clean"));
}

#[test]
fn clean_first_listing_still_accepts_windows_edit() {
    for in_flight in [false,true] {
        let (mut rig, vars) = synced_from_guest(if in_flight { "clean-inflight" } else { "clean-queued" },now_ms()-2*HOUR_MS,true);
        settle(&mut rig);
        rig.guest.write("doc.bin",b"legitimate Windows edit");
        rig.guest.stamps.insert("DOC.BIN".into(),now_ms());
        let req=ServiceReq::ShareGet { name:"doc.bin".into() };
        if in_flight { rig.h.in_flight=Some((req,rig.now)); } else { rig.h.queue.push_back(req); }
        assert_eq!(rig.host("doc.bin").as_deref(),Some(&b"old version"[..]),"not fetched before clean stop");
        new_session(&mut rig,Some(&vars));
        rig.h.in_flight=None;rig.h.queue.clear(); // old wire requests do not survive a boot
        rig.run(24);
        assert_eq!(rig.host("doc.bin").as_deref(),Some(&b"legitimate Windows edit"[..]));
        assert!(rig.host("doc (Windows copy).bin").is_none());
    }
}

#[test]
fn recovery_does_not_divert_a_later_normal_edit_or_loop_on_restart() {
    let (mut rig, vars) = synced_from_guest("recovery-later-edit", now_ms()-2*HOUR_MS, true);
    settle(&mut rig);
    rig.guest.write("doc.bin", b"crash recovery bytes");
    rig.guest.stamps.insert("DOC.BIN".into(), now_ms());
    rig.h.share=None;
    new_session(&mut rig,Some(&vars));rig.run(24);settle(&mut rig);
    rig.guest.write("doc.bin",b"later legitimate edit");
    rig.guest.stamps.insert("DOC.BIN".into(),now_ms()+HOUR_MS);
    rig.run(24);
    assert_eq!(rig.host("doc.bin").as_deref(),Some(&b"later legitimate edit"[..]));
    assert!(rig.host("doc (Windows copy 2).bin").is_none());
    settle(&mut rig);rig.h.share=None;new_session(&mut rig,Some(&vars));rig.run(24);
    assert!(rig.host("doc (Windows copy) (Windows copy).bin").is_none());
}

#[test]
fn failed_recovery_copy_single_keeps_windows_until_retry_succeeds() {
    use crate::agent_console::share::host_destination::{LINK_FAULT, CONFLICT_COPY_FAULT};
    let (mut rig, vars) = synced_from_guest("recovery-copy-fails", now_ms()-2*HOUR_MS, true);
    settle(&mut rig);
    rig.guest.write("doc.bin", b"legitimate Windows edit before stop");
    rig.guest.stamps.insert("DOC.BIN".into(),now_ms());
    rig.h.share=None;new_session(&mut rig,Some(&vars));
    let puts=rig.guest.puts.len();
    LINK_FAULT.with(|f| f.set(Some(libc::ENOTSUP)));
    CONFLICT_COPY_FAULT.with(|f| f.set(Some(libc::ENOSPC)));
    rig.run(24);
    LINK_FAULT.with(|f| f.set(None));CONFLICT_COPY_FAULT.with(|f| f.set(None));
    assert_eq!(rig.guest.content("doc.bin"),Some(&b"legitimate Windows edit before stop"[..]),"Windows version was overwritten after its copy could not be kept");
    assert_eq!(rig.guest.puts.len(),puts,"Mac version sent after failed preservation");
    assert_eq!(rig.host("doc.bin").as_deref(),Some(&b"old version"[..]));
    assert!(rig.h.share.as_ref().unwrap().engine.recovery_copy("doc.bin"));
    assert!(rig.host("doc (Windows copy).bin").is_none());
    rig.run(24);
    assert_eq!(rig.host("doc (Windows copy).bin").as_deref(),Some(&b"legitimate Windows edit before stop"[..]));
    assert_eq!(rig.guest.content("doc.bin"),Some(&b"old version"[..]));
}

#[test]
fn failed_recovery_copy_single_survives_killed_session() {
    use crate::agent_console::share::host_destination::{LINK_FAULT, CONFLICT_COPY_FAULT};
    let (mut rig, vars) = synced_from_guest("recovery-copy-restart", now_ms()-2*HOUR_MS, true);
    settle(&mut rig);
    rig.guest.write("doc.bin", b"legitimate Windows edit before stop");
    rig.guest.stamps.insert("DOC.BIN".into(),now_ms());
    rig.h.share=None;new_session(&mut rig,Some(&vars));
    let puts=rig.guest.puts.len();
    LINK_FAULT.with(|f| f.set(Some(libc::ENOTSUP)));
    CONFLICT_COPY_FAULT.with(|f| f.set(Some(libc::ENOSPC)));
    let gets=rig.guest.gets.len();
    for _ in 0..16 { rig.run(1); if rig.guest.gets.len()>gets { break; } }
    let paths=[".share-sync",".share-sync-puts"].map(|suffix| PathBuf::from(format!("{}{suffix}",vars.display())));
    let disk=paths.each_ref().map(|p| std::fs::read(p).ok());
    rig.h.share=None; // discard tidy Drop writes: restore exact state at the simulated kill
    for (p,bytes) in paths.iter().zip(disk) { if let Some(bytes)=bytes { std::fs::write(p,bytes).unwrap(); } else { let _=std::fs::remove_file(p); } }
    new_session(&mut rig,Some(&vars));
    LINK_FAULT.with(|f| f.set(None));CONFLICT_COPY_FAULT.with(|f| f.set(None));
    assert_eq!(rig.guest.content("doc.bin"),Some(&b"legitimate Windows edit before stop"[..]),"Windows version overwritten after restart");
    assert_eq!(rig.guest.puts.len(),puts,"Mac version sent after failed preservation");
    assert_eq!(rig.host("doc.bin").as_deref(),Some(&b"old version"[..]));

    assert!(rig.host("doc (Windows copy).bin").is_none());
    rig.run(24);
    assert_eq!(rig.host("doc.bin").as_deref(),Some(&b"old version"[..]));
    assert!(rig.host("doc (Windows copy).bin").is_some(),"Windows version overwritten after restart");
    assert_eq!(rig.host("doc (Windows copy).bin").as_deref(),Some(&b"legitimate Windows edit before stop"[..]));
    assert_eq!(rig.guest.content("doc.bin"),Some(&b"old version"[..]));
}

#[test]
fn failed_recovery_copy_single_survives_clean_shutdown() {
    use crate::agent_console::share::host_destination::{LINK_FAULT, CONFLICT_COPY_FAULT};
    let (mut rig, vars) = synced_from_guest("recovery-copy-clean-stop", now_ms()-2*HOUR_MS, true);
    settle(&mut rig);
    rig.guest.write("doc.bin", b"legitimate Windows edit before stop");
    rig.guest.stamps.insert("DOC.BIN".into(),now_ms());
    rig.h.share=None;new_session(&mut rig,Some(&vars));
    let puts=rig.guest.puts.len();
    LINK_FAULT.with(|f| f.set(Some(libc::ENOTSUP)));
    CONFLICT_COPY_FAULT.with(|f| f.set(Some(libc::ENOSPC)));
    let gets=rig.guest.gets.len();
    for _ in 0..16 { rig.run(1); if rig.guest.gets.len()>gets { break; } }
    let share=rig.h.share.as_mut().unwrap();
    share.sync_file.as_mut().unwrap().finish_clean(&mut share.engine);
    assert!(std::fs::read_to_string(format!("{}.share-sync",vars.display())).unwrap().contains("session unclean"), "unresolved recovery was cleared on clean shutdown");
    new_session(&mut rig,Some(&vars));
    LINK_FAULT.with(|f| f.set(None));CONFLICT_COPY_FAULT.with(|f| f.set(None));
    assert_eq!(rig.guest.content("doc.bin"),Some(&b"legitimate Windows edit before stop"[..]),"Windows version overwritten after restart");
    assert_eq!(rig.guest.puts.len(),puts,"Mac version sent after failed preservation");
    assert_eq!(rig.host("doc.bin").as_deref(),Some(&b"old version"[..]));

    assert!(rig.host("doc (Windows copy).bin").is_none());
    rig.run(24);
    assert_eq!(rig.host("doc.bin").as_deref(),Some(&b"old version"[..]));
    assert!(rig.host("doc (Windows copy).bin").is_some(),"Windows version overwritten after restart");
    assert_eq!(rig.host("doc (Windows copy).bin").as_deref(),Some(&b"legitimate Windows edit before stop"[..]));
    assert_eq!(rig.guest.content("doc.bin"),Some(&b"old version"[..]));
}

#[test]
fn recovery_kept_then_killed_before_put_keeps_both_with_or_without_put_mark() { kept_before_put(false, false); }

#[test]
fn recovery_kept_then_clean_shutdown_before_put_keeps_both() { kept_before_put(true, false); }

#[test]
fn recovery_kept_then_a_windows_edit_before_the_stop_is_kept_too() { kept_before_put(false, true); kept_before_put(true, true); }

/// The state thread has written `needle` to the versions (bounded: a failing test goes on).
fn wait_versions(vars: &Path, needle: &str) {
    for _ in 0..2000 {
        if std::fs::read_to_string(state_path(vars)).is_ok_and(|text| text.contains(needle)) { return; }
        std::thread::sleep(Duration::from_millis(1));
    }
}

/// #675: the recovery kept the Windows version beside the Mac copy, and the VM stops before the
/// Mac copy's PUT is confirmed. The next session sends the Mac copy again and keeps no second,
/// identical Windows copy; a Windows edit made after the first copy (`edited`) is kept as well.
fn kept_before_put(clean: bool, edited: bool) {
    for marked in [false,true] {
        let label=format!("kept-{}-{}{}",if clean { "clean" } else { "kill" },if marked { "mark" } else { "unmarked" },if edited { "-edited" } else { "" });
        let (mut rig,vars)=synced_from_guest(&label,now_ms()-2*HOUR_MS,true);
        let kept_ms=now_ms();
        settle(&mut rig);rig.guest.write("doc.bin",b"Windows before kill");rig.guest.stamps.insert("DOC.BIN".into(),kept_ms);
        rig.h.share=None;new_session(&mut rig,Some(&vars));
        let gets=rig.guest.gets.len();
        for _ in 0..16 { rig.run(1);if rig.guest.gets.len()>gets { break; } }
        assert_eq!(rig.host("doc (Windows copy).bin").as_deref(),Some(&b"Windows before kill"[..]));
        // The kept version as the previous one, written before the Mac copy's PUT can be marked.
        wait_versions(&vars,&format!(" {} {kept_ms}\n",b"Windows before kill".len()));
        if edited {
            rig.guest.write("doc.bin",b"Windows edited again");rig.guest.stamps.insert("DOC.BIN".into(),kept_ms+60_000);
        }
        if marked {
            let share=rig.h.share.as_mut().unwrap();share.mark_put("doc.bin",rig.now);
            if let Some(file)=share.sync_file.as_ref() { file.wait_marks(); }
        }
        if clean {
            let share=rig.h.share.as_mut().unwrap();
            share.sync_file.as_mut().unwrap().finish_clean(&mut share.engine);
            assert!(std::fs::read_to_string(format!("{}.share-sync",vars.display())).unwrap().contains("session unclean"),"recovery PUT not confirmed but session marked clean");
        }
        let paths=[".share-sync",".share-sync-puts"].map(|suffix| PathBuf::from(format!("{}{suffix}",vars.display())));
        let disk=paths.each_ref().map(|p| std::fs::read(p).ok());rig.h.share=None;
        for (p,bytes) in paths.iter().zip(disk) { if let Some(bytes)=bytes { std::fs::write(p,bytes).unwrap(); }else{let _=std::fs::remove_file(p);} }
        new_session(&mut rig,Some(&vars));
        let puts=rig.guest.puts.len();
        rig.run(24);
        assert_eq!(rig.host("doc.bin").as_deref(),Some(&b"old version"[..]));
        assert_eq!(rig.host("doc (Windows copy).bin").as_deref(),Some(&b"Windows before kill"[..]));
        if edited {
            assert_eq!(rig.host("doc (Windows copy 2).bin").as_deref(),Some(&b"Windows edited again"[..]),"{label}: the Windows edit made since was not kept");
            assert_eq!(rig.host_names(),["doc (Windows copy 2).bin","doc (Windows copy).bin","doc.bin"],"{label}");
        } else {
            assert_eq!(rig.host_names(),["doc (Windows copy).bin","doc.bin"],"{label}: the kept Windows version was kept again");
        }
        assert!(rig.guest.puts[puts..].iter().any(|name| name=="doc.bin"),"{label}: the Mac copy was not sent: {:?}",&rig.guest.puts[puts..]);
        assert_eq!(rig.guest.content("doc.bin"),Some(&b"old version"[..]));
    }
}

#[test]
fn comparing_equal_bytes_after_a_crash_preserves_the_previous_version_for_rollback() {
    let (mut rig, vars, v0) = synced_v1("unclean-touch-rollback");
    rig.h.share = None;
    rig.guest.stamps.insert("DOC.BIN".into(), v0 + 120_000);
    restart_then_rollback(rig, &vars, v0, &["doc.bin"]);
}

#[test]
fn a_mark_without_versions_does_not_duplicate_the_same_bytes_on_a_rounded_drive() {
    let mut rig = Rig::new("rounded-mark-only");
    let vars = vars(&rig);
    let path = rig.dir.join("doc.bin");
    let stamp = now_ms() / 2_000 * 2_000;
    std::fs::write(&path, b"saved").unwrap();
    std::fs::File::options().write(true).open(&path).unwrap()
        .set_modified(std::time::UNIX_EPOCH + Duration::from_millis(stamp as u64)).unwrap();
    let inode = rig.inode("doc.bin");
    rig.guest.write("doc.bin", b"saved");
    rig.guest.stamps.insert("DOC.BIN".into(), stamp + 123);
    // As after a kill between the rename and the first versions write.
    new_session(&mut rig, Some(&vars));
    rig.h.share.as_mut().unwrap().mark_fetched("doc.bin", rig.now);
    rig.h.share = None;
    new_session(&mut rig, Some(&vars));
    rig.run(24);
    assert_eq!(rig.guest.gets, ["doc.bin"]);
    assert_eq!(rig.host_names(), ["doc.bin"]);
    assert_eq!(rig.inode("doc.bin"), inode);
    assert!(rig.guest.puts.is_empty());
    assert!(!rig.h.share.as_ref().unwrap().engine.recovery_pending());
    new_session(&mut rig, Some(&vars));
    assert!(!rig.h.share.as_ref().unwrap().sync_file.as_ref().unwrap().previous_unclean);
    rig.assert_settled();
}

#[test]
fn unclean_first_listing_keeps_mac_and_windows_versions() {
    for empty in [false, true] {
        let (mut rig, vars) = synced_from_guest(if empty { "unclean-empty" } else { "unclean-edit" }, now_ms()-2*HOUR_MS, true);
        settle(&mut rig);
        let good = rig.host("doc.bin").unwrap();
        rig.guest.write("doc.bin", if empty { b"" } else { b"recovered Windows bytes" });
        rig.guest.stamps.insert("DOC.BIN".into(), now_ms());
        rig.h.share = None; // Drop is not a clean guest shutdown.
        new_session(&mut rig, Some(&vars));
        rig.run(24);
        assert_eq!(rig.host("doc.bin"), Some(good.clone()), "unclean guest version replaced Mac");
        if !empty {
            assert_eq!(rig.host("doc (Windows copy).bin").as_deref(), Some(&b"recovered Windows bytes"[..]));
            assert_eq!(rig.guest.content("doc (Windows copy).bin"), Some(&b"recovered Windows bytes"[..]));
        } else { assert!(rig.host("doc (Windows copy).bin").is_none()); }
        assert_eq!(rig.guest.content("doc.bin"), Some(good.as_slice()));
    }
}
