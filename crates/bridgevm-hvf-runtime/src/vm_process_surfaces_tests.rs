use super::super::{GpuSurface, VenusStack};
use super::*;

pub(crate) fn surfaces() -> DeviceSurfaces {
    DeviceSurfaces {
        evidence_dir: "/ev".into(),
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

#[test]
fn tools_never_replace_or_enable_writes_to_the_boot_disk() {
    let mut surfaces = surfaces();
    assert!(values(&surfaces, "BRIDGEVM_DATA_DISKS").is_empty());
    surfaces.data_disks = vec!["/a b.raw".into(), "/c.raw".into()];
    assert_eq!(
        values(&surfaces, "BRIDGEVM_DATA_DISKS"),
        ["/a b.raw\n/c.raw"]
    );
    assert!(values(&surfaces, "BRIDGEVM_SECOND_DISPLAY").is_empty());
    surfaces.second_display = true;
    assert_eq!(values(&surfaces, "BRIDGEVM_SECOND_DISPLAY"), ["1"]);
    assert!(values(&surfaces, "BRIDGEVM_SUSPEND_STATE").is_empty());
    surfaces.suspend_state = Some("/vm/suspend.state".into());
    surfaces.rollback_dir = Some("/vm/rollback".into());
    assert_eq!(values(&surfaces, "BRIDGEVM_ROLLBACK_DIR"), ["/vm/rollback"]);
    assert_eq!(
        values(&surfaces, "BRIDGEVM_SUSPEND_STATE"),
        ["/vm/suspend.state"]
    );
    surfaces.guest_tools = Some("/tools.raw".into());
    assert_eq!(values(&surfaces, "BRIDGEVM_GUEST_TOOLS"), ["/tools.raw"]);
    assert!(values(&surfaces, "BRIDGEVM_NVME_DISK").is_empty());
}

#[test]
fn only_an_opted_in_linux_guest_gets_el2() {
    let mut vm = surfaces();
    let setting = "BRIDGEVM_NESTED_VIRTUALIZATION";
    vm.linux_guest = true;
    assert!(values(&vm, setting).is_empty());
    vm.nested_virtualization = true;
    assert_eq!(values(&vm, setting), ["1"]);
    vm.linux_guest = false;
    assert!(values(&vm, setting).is_empty());
}

#[test]
fn both_guests_run_past_serial_logs_and_linux_uses_one_display() {
    let mut surfaces = surfaces();
    assert_eq!(
        values(&surfaces, "BRIDGEVM_BOOT_PROBE_STOP_ON_LINUX"),
        ["0"]
    );
    assert_eq!(values(&surfaces, "BRIDGEVM_RAMFB"), ["1"]);
    assert!(values(&surfaces, "BRIDGEVM_LINUX_KEYBOARD").is_empty());
    assert!(values(&surfaces, "BRIDGEVM_RTC_UTC").is_empty());
    surfaces.linux_guest = true;
    surfaces.virtio_gpu_2d = true;
    assert_eq!(
        values(&surfaces, "BRIDGEVM_BOOT_PROBE_STOP_ON_LINUX"),
        ["0"]
    );
    assert_eq!(values(&surfaces, "BRIDGEVM_LINUX_KEYBOARD"), ["1"]);
    assert_eq!(values(&surfaces, "BRIDGEVM_RTC_UTC"), ["1"]);
    assert_eq!(values(&surfaces, "BRIDGEVM_VIRTIO_GPU"), ["1"]);
    assert!(values(&surfaces, "BRIDGEVM_RAMFB").is_empty());
}

#[test]
fn the_microphone_opens_only_with_the_users_setting_on_an_audio_vm() {
    let mut surfaces = surfaces();
    let microphone = |surfaces: &DeviceSurfaces| values(surfaces, "BRIDGEVM_HDA_MICROPHONE");
    surfaces.hda_audio = true;
    assert!(microphone(&surfaces).is_empty(), "off by default");
    surfaces.hda_microphone = true;
    assert_eq!(microphone(&surfaces), ["1"]);
    surfaces.hda_audio = false;
    assert!(
        microphone(&surfaces).is_empty(),
        "no HDA device, no microphone"
    );
}

#[test]
fn port_forwards_reach_the_nat_of_a_networked_vm() {
    let mut surfaces = surfaces();
    surfaces.net_forwards = vec![(8080, 80), (3390, 3389)];
    assert!(
        values(&surfaces, "BRIDGEVM_NET_FORWARD").is_empty(),
        "no NIC, no forwards"
    );
    surfaces.virtio_net = true;
    assert_eq!(
        values(&surfaces, "BRIDGEVM_NET_FORWARD"),
        ["8080:80,3390:3389"]
    );
    surfaces.net_forwards.clear();
    assert!(values(&surfaces, "BRIDGEVM_NET_FORWARD").is_empty());
}

/// Every value `key` takes in the helper environment, in order.
fn values(surfaces: &DeviceSurfaces, key: &str) -> Vec<String> {
    env(surfaces)
        .into_iter()
        .filter(|(name, _)| *name == key)
        .map(|(_, value)| value)
        .collect()
}

#[test]
fn print_jobs_land_in_the_evidence_folder() {
    assert_eq!(
        values(&surfaces(), "BRIDGEVM_VIRTIO_CONSOLE_PRINT_DIR"),
        ["/ev/print"]
    );
}

#[test]
fn guest_tools_update_reaches_the_agent_console() {
    let mut surfaces = surfaces();
    assert!(values(&surfaces, "BRIDGEVM_VIRTIO_CONSOLE_AGENT_UPDATE").is_empty());
    surfaces.agent_update = Some(super::super::AgentUpdateSurface {
        dir: "/app/scripts/win-assets".into(),
        marker: "/vm/metadata/agent-update.json".into(),
        session: "s-1".into(),
    });
    assert_eq!(
        values(&surfaces, "BRIDGEVM_VIRTIO_CONSOLE_AGENT_UPDATE"),
        ["/app/scripts/win-assets"]
    );
    assert_eq!(
        values(&surfaces, "BRIDGEVM_VIRTIO_CONSOLE_AGENT_UPDATE_MARKER"),
        ["/vm/metadata/agent-update.json"]
    );
    assert_eq!(
        values(&surfaces, "BRIDGEVM_VIRTIO_CONSOLE_AGENT_UPDATE_SESSION"),
        ["s-1"]
    );
}

#[test]
fn host_stop_request_is_fixed_and_opt_in() {
    let mut surfaces = surfaces();
    let stop =
        |surfaces: &DeviceSurfaces| values(surfaces, "BRIDGEVM_HOST_DIAGNOSTIC_STOP_REQUEST");
    assert!(stop(&surfaces).is_empty());
    surfaces.host_diagnostic_stop = true;
    assert_eq!(stop(&surfaces), ["/ev/diagnostic-stop.request"]);
}

#[test]
fn the_ramfb_thread_has_its_own_period_and_the_shared_cadence_is_unchanged() {
    let surfaces = surfaces();
    assert_eq!(
        values(&surfaces, "BRIDGEVM_RAMFB_DISPLAY_EXPORT_MS"),
        ["33"]
    );
    assert_eq!(values(&surfaces, "BRIDGEVM_DISPLAY_EXPORT_MS"), ["100"]);
    let readback = values(&surfaces, "BRIDGEVM_VIRTIO_GPU_SCANOUT_READBACK_MS");
    assert_eq!(
        readback,
        ["100"],
        "virtio-gpu readback keeps display_export_ms"
    );
}

#[test]
fn only_the_users_durable_disk_choice_makes_every_flush_a_full_sync() {
    let mut surfaces = surfaces();
    assert!(values(&surfaces, "BRIDGEVM_NVME_FLUSH").is_empty());
    surfaces.nvme_durable_flush = true;
    assert_eq!(values(&surfaces, "BRIDGEVM_NVME_FLUSH"), ["durable"]);
}

#[test]
fn the_2d_display_device_adds_exactly_the_device_switch() {
    let mut surfaces = surfaces();
    let without = env(&surfaces);
    surfaces.virtio_gpu_2d = true;
    let with = env(&surfaces);
    let added: Vec<_> = with
        .iter()
        .filter(|entry| !without.contains(entry))
        .collect();
    // No 3D backend, PCI id override, bind alias or trace: the default 1AF4:1050 device.
    assert_eq!(added, [&("BRIDGEVM_VIRTIO_GPU", "1".to_string())]);
    assert_eq!(with.len(), without.len() + 1);
}

#[test]
fn three_d_wins_when_both_gpu_surfaces_are_set() {
    let mut surfaces = surfaces();
    surfaces.virtio_gpu_3d = Some(GpuSurface {
        device_id: Some("1050".to_string()),
        stack: VenusStack::prefix("/prefix".as_ref()),
    });
    let three_d = env(&surfaces);
    surfaces.virtio_gpu_2d = true;
    assert_eq!(env(&surfaces), three_d);
    assert_eq!(values(&surfaces, "BRIDGEVM_VIRTIO_GPU"), ["1"]);
    assert_eq!(values(&surfaces, "BRIDGEVM_VIRTIO_GPU_3D"), ["1"]);
}

#[test]
fn a_linux_guest_gets_venus_without_the_direct3d_parts() {
    let mut surfaces = surfaces();
    surfaces.virtio_gpu_3d = Some(GpuSurface {
        device_id: Some("1050".to_string()),
        stack: VenusStack::prefix("/prefix".as_ref()),
    });
    assert!(values(&surfaces, "BRIDGEVM_LINUX_VENUS").is_empty());
    assert_eq!(values(&surfaces, "NPT_BACKEND"), ["dxmt"]);
    surfaces.linux_guest = true;
    assert_eq!(values(&surfaces, "BRIDGEVM_LINUX_VENUS"), ["1"]);
    assert_eq!(values(&surfaces, "BRIDGEVM_VIRTIO_GPU_3D"), ["1"]);
    assert!(values(&surfaces, "NPT_BACKEND").is_empty());
    assert!(values(&surfaces, "NPT_D3D11_LIBRARY_PATH").is_empty());
}

#[test]
fn the_mac_screens_refresh_rate_reaches_the_vmm_for_either_gpu_device() {
    let mut surfaces = surfaces();
    assert!(values(&surfaces, "BRIDGEVM_DISPLAY_REFRESH_HZ").is_empty());
    surfaces.display_refresh_hz = Some(144);
    surfaces.virtio_gpu_2d = true;
    assert_eq!(values(&surfaces, "BRIDGEVM_DISPLAY_REFRESH_HZ"), ["144"]);
    surfaces.virtio_gpu_3d = Some(GpuSurface {
        device_id: None,
        stack: VenusStack::prefix("/prefix".as_ref()),
    });
    assert_eq!(values(&surfaces, "BRIDGEVM_DISPLAY_REFRESH_HZ"), ["144"]);
}

#[test]
fn only_the_users_resolution_choice_reaches_the_vmm_verbatim() {
    let mut surfaces = surfaces();
    assert!(values(&surfaces, "BRIDGEVM_GUEST_RESOLUTION").is_empty());
    surfaces.guest_resolution = Some("1920x1080".to_string());
    assert_eq!(
        values(&surfaces, "BRIDGEVM_GUEST_RESOLUTION"),
        ["1920x1080"]
    );
}

#[test]
fn an_installer_iso_starts_after_the_disk_and_may_go_missing() {
    let mut surfaces = surfaces();
    let iso = std::env::temp_dir().join(format!("bv-linux-{}.iso", std::process::id()));
    surfaces.installer_iso = Some(iso.clone());
    assert!(values(&surfaces, "BRIDGEVM_INSTALLER_ISO").is_empty());
    std::fs::write(&iso, b"iso").unwrap();
    let paths = values(&surfaces, "BRIDGEVM_INSTALLER_ISO");
    let first = values(&surfaces, "BRIDGEVM_DISK_BOOTS_FIRST");
    std::fs::remove_file(&iso).unwrap();
    assert_eq!(paths, [iso.display().to_string()]);
    assert_eq!(first, ["1"]);
}
