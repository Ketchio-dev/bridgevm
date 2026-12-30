use super::*;
use crate::{prepare, test_support::Fixture, DeviceSurfaces};
use bridgevm_hvf::snapshot_pair::{create_snapshot, restore_snapshot};
use std::fs;
use std::os::unix::fs::PermissionsExt;

fn logged_surfaces(evidence_dir: std::path::PathBuf) -> DeviceSurfaces {
    DeviceSurfaces {
        evidence_dir,
        display_export_ms: 100,
        input_control: None,
        virtio_gpu_3d: None,
        virtio_gpu_2d: false,
        nvme_buffered_io: false,
        nvme_durable_flush: false,
        guest_resolution: None,
        display_refresh_hz: None,
        clipboard_sync: false,
        share: None,
        virtio_net: false,
        net_forwards: Vec::new(),
        hda_audio: false,
        hda_microphone: false,
        gamepad: false,
        camera_app_pid: None,
        agent_update: None,
        guest_tools: None,
        data_disks: Vec::new(),
        suspend_state: None,
        rollback_dir: None,
        second_display: false,
        linux_guest: false,
        nested_virtualization: false,
        installer_iso: None,
        host_diagnostic_stop: false,
    }
}

/// A helper that fails, or is stopped by Force Stop, leaves no stop save of
/// its own: the runtime syncs the media it used, the restored generation
/// here. That file is made unreadable so the sync's failure shows the file it
/// opened, reported with the helper's own line.
#[test]
fn failed_or_cancelled_helper_still_syncs_its_selected_media() {
    for cancel in [false, true] {
        let fixture = Fixture::new();
        let (disk, vars) = (fixture.root.join("disk.raw"), fixture.root.join("vars.fd"));
        let snapshot = fixture.root.join("saved.snapshot");
        create_snapshot(&disk, &vars, &snapshot, "vm").unwrap();
        restore_snapshot(&snapshot, &disk, &vars).unwrap();
        let (selected, _) = LockedPair::open(&disk, &vars).unwrap().paths().unwrap();
        assert_ne!(selected, fs::canonicalize(&disk).unwrap());
        fs::set_permissions(&selected, fs::Permissions::from_mode(0o000)).unwrap();
        let started = fixture.root.join("started");
        let body = if cancel {
            format!("touch '{}'; exec sleep 30", started.display())
        } else {
            "exit 1".into()
        };
        let mut launch = fixture.launch(fixture.script("helper.sh", &body));
        let evidence = fixture.root.join("evidence");
        fs::create_dir(&evidence).unwrap();
        launch.surfaces = Some(logged_surfaces(evidence.clone()));
        let prepared = prepare(fixture.manifest(), "sync fixture").unwrap();
        let cancelled = || cancel && started.exists();
        let outcome = run_prepared_vm(&prepared, &launch, &cancelled, &|_| ());
        fs::set_permissions(&selected, fs::Permissions::from_mode(0o600)).unwrap();
        match outcome {
            Ok(()) => assert!(cancel),
            Err(error) => assert!(!cancel && error.to_string().contains("VM helper failed")),
        }
        let log = fs::read_to_string(evidence.join("run.log")).unwrap();
        let reported = log.lines().filter(|l| *l == "BVSTORAGE final-save-failed");
        assert_eq!(reported.count(), 1, "cancel={cancel}: {log:?}");
    }
}

/// The data disks owe the same F_FULLFSYNC. One that was missing at the start is not reported.
#[test]
fn a_failed_helper_still_syncs_its_data_disks() {
    for (readable, failures) in [(true, 0), (false, 1)] {
        let fixture = Fixture::new();
        let data = fixture.root.join("data-1.raw");
        fs::write(&data, b"data").unwrap();
        if !readable {
            fs::set_permissions(&data, fs::Permissions::from_mode(0o000)).unwrap();
        }
        let mut launch = fixture.launch(fixture.script("helper.sh", "exit 1"));
        let evidence = fixture.root.join("evidence");
        fs::create_dir(&evidence).unwrap();
        let mut surfaces = logged_surfaces(evidence.clone());
        surfaces.data_disks = vec![fixture.root.join("unplugged.raw"), data];
        launch.surfaces = Some(surfaces);
        let prepared = prepare(fixture.manifest(), "data disk sync fixture").unwrap();
        run_prepared_vm(&prepared, &launch, &|| false, &|_| ()).unwrap_err();
        let log = fs::read_to_string(evidence.join("run.log")).unwrap_or_default();
        let reported = log.lines().filter(|l| *l == "BVSTORAGE final-save-failed");
        assert_eq!(reported.count(), failures, "readable={readable}: {log:?}");
    }
}

/// A guest reset hands the media to the next helper: the runtime syncs the
/// files this one used, the restored generation here, before it starts.
#[test]
fn a_guest_reset_syncs_the_selected_media_first() {
    let fixture = Fixture::new();
    let (disk, vars) = (fixture.root.join("disk.raw"), fixture.root.join("vars.fd"));
    let snapshot = fixture.root.join("saved.snapshot");
    create_snapshot(&disk, &vars, &snapshot, "vm").unwrap();
    restore_snapshot(&snapshot, &disk, &vars).unwrap();
    let (selected, _) = LockedPair::open(&disk, &vars).unwrap().paths().unwrap();
    fs::set_permissions(&selected, fs::Permissions::from_mode(0o000)).unwrap();
    let launch =
        fixture.launch(fixture.script("reset.sh", "[ $BRIDGEVM_RESET_GENERATION = 1 ] || exit 42"));
    let prepared = prepare(fixture.manifest(), "reset sync fixture").unwrap();
    let outcome = run_prepared_vm(&prepared, &launch, &|| false, &|_| ());
    fs::set_permissions(&selected, fs::Permissions::from_mode(0o600)).unwrap();
    let error = outcome.unwrap_err().to_string();
    assert!(error.contains("flush storage before reset"), "{error}");
}

/// Windows restarts as often as it likes in one session.
#[test]
fn each_guest_reset_starts_the_next_generation() {
    let fixture = Fixture::new();
    let marker = fixture.root.join("generations");
    let helper = fixture.script(
        "reset.sh",
        &format!(
            "echo $BRIDGEVM_RESET_GENERATION >> '{}'; [ $BRIDGEVM_RESET_GENERATION = 120 ] || exit 42",
            marker.display()
        ),
    );
    let prepared = prepare(fixture.manifest(), "reset fixture").unwrap();
    let launch = fixture.launch(helper);
    run_prepared_vm(&prepared, &launch, &|| false, &|_| ()).unwrap();
    let generations: String = (0..=120).map(|n| format!("{n}\n")).collect();
    assert_eq!(fs::read_to_string(marker).unwrap(), generations);
}
