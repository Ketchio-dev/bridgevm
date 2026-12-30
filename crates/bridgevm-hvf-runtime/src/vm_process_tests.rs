//! The helper environment is exactly the manifest, nothing else.

use super::*;
use crate::manifest::LaunchManifest;
use std::io::Write;
use std::path::Path;

fn manifest_for(disk: &Path, vars: &Path) -> LaunchManifest {
    let text = format!(
        r#"{{"version": 1, "disk": "{}", "uefi_vars": "{}", "ram_mib": 6144, "vcpus": 4}}"#,
        disk.display(),
        vars.display()
    );
    LaunchManifest::parse(&text).expect("valid manifest")
}

fn scratch(tag: &str) -> (std::path::PathBuf, std::path::PathBuf) {
    let dir = std::env::temp_dir();
    let disk = dir.join(format!("bv-vmproc-{tag}-{}.raw", std::process::id()));
    let vars = dir.join(format!("bv-vmproc-{tag}-{}.fd", std::process::id()));
    std::fs::write(&disk, b"disk").unwrap();
    std::fs::write(&vars, b"vars").unwrap();
    (disk, vars)
}

#[test]
fn the_environment_is_the_manifest_and_only_the_manifest() {
    let (disk, vars) = scratch("env");
    let manifest = manifest_for(&disk, &vars);
    let launch = HelperLaunch {
        helper: "/bin/true".into(),
        firmware_code: "/fw/code.fd".into(),
        watchdog_ms: Some(600_000),
        agent_control: None,
        surfaces: None,
        tpm: None,
    };
    let env = helper_env(&manifest, &launch);
    // Every value traces to the manifest or the launch facts.
    let get = |k: &str| {
        env.iter()
            .find(|(name, _)| *name == k)
            .map(|(_, v)| v.clone())
            .unwrap_or_else(|| panic!("{k} missing"))
    };
    assert_eq!(get("BRIDGEVM_NVME_DISK"), disk.display().to_string());
    assert_eq!(
        get("BRIDGEVM_AARCH64_UEFI_VARS"),
        vars.display().to_string()
    );
    assert_eq!(get("BRIDGEVM_AARCH64_UEFI_CODE"), "/fw/code.fd");
    assert_eq!(get("BRIDGEVM_RAM_MIB"), "6144");
    assert_eq!(get("BRIDGEVM_SMP_CPUS"), "4");
    assert_eq!(get("BRIDGEVM_BOOT_PROBE_WATCHDOG_MS"), "600000");
    // Product mode is not optional: reset means process recreation.
    assert_eq!(get("BRIDGEVM_EXIT_ON_RESET"), "1");
    // Nothing beyond the allowlist (headless boots disable xHCI).
    assert_eq!(env.len(), 10);
    let _ = std::fs::remove_file(&disk);
    let _ = std::fs::remove_file(&vars);
}

#[test]
fn spawn_gets_a_cleared_environment_and_the_generation() {
    let (disk, vars) = scratch("spawn");
    let manifest = manifest_for(&disk, &vars);
    // A shell script that prints its entire environment proves env_clear:
    // anything inherited from cargo/test env would show up here.
    let dir = std::env::temp_dir();
    let script = dir.join(format!("bv-vmproc-script-{}.sh", std::process::id()));
    let out_path = dir.join(format!("bv-vmproc-out-{}.txt", std::process::id()));
    let _ = std::fs::remove_file(&script);
    let _ = std::fs::remove_file(&out_path);
    {
        let mut file = std::fs::File::create(&script).unwrap();
        writeln!(file, "#!/bin/sh\nenv > {}", out_path.display()).unwrap();
    }
    let mut perms = std::fs::metadata(&script).unwrap().permissions();
    std::os::unix::fs::PermissionsExt::set_mode(&mut perms, 0o755);
    std::fs::set_permissions(&script, perms).unwrap();

    let launch = HelperLaunch {
        helper: script.clone(),
        firmware_code: "/fw/code.fd".into(),
        watchdog_ms: Some(1000),
        agent_control: None,
        surfaces: None,
        tpm: None,
    };
    let mut child = spawn_helper(&manifest, &launch, 7).expect("spawn");
    assert!(child.wait().expect("wait").success());
    let out = std::fs::read_to_string(&out_path).expect("env dump");
    assert!(out.contains("BRIDGEVM_RESET_GENERATION=7"));
    assert!(out.contains("BRIDGEVM_EXIT_ON_RESET=1"));
    // The test process's own environment must NOT leak through. CARGO_* is
    // guaranteed present in the parent under `cargo test`.
    assert!(
        !out.contains("CARGO"),
        "inherited environment leaked into the helper: {out}"
    );
    let _ = std::fs::remove_file(&script);
    let _ = std::fs::remove_file(&out_path);
    let _ = std::fs::remove_file(&disk);
    let _ = std::fs::remove_file(&vars);
}

#[test]
fn a_linux_guest_gets_the_console_for_its_own_agent() {
    let (disk, vars) = scratch("linux-agent");
    let mut launch = HelperLaunch {
        helper: "/bin/true".into(),
        firmware_code: "/fw/code.fd".into(),
        watchdog_ms: None,
        agent_control: Some("/run/agent.ctl".into()),
        surfaces: Some(super::surfaces::tests::surfaces()),
        tpm: None,
    };
    let names = |launch: &HelperLaunch| -> Vec<_> {
        let env = helper_env(&manifest_for(&disk, &vars), launch);
        env.into_iter().map(|(name, _)| name).collect()
    };
    assert!(!names(&launch).contains(&"BRIDGEVM_QEMU_GUEST_AGENT"));
    launch.surfaces.as_mut().unwrap().linux_guest = true;
    let linux = names(&launch);
    for name in [
        "BRIDGEVM_VIRTIO_CONSOLE",
        "BRIDGEVM_VIRTIO_CONSOLE_CTL",
        "BRIDGEVM_QEMU_GUEST_AGENT",
    ] {
        assert!(linux.contains(&name), "{name}");
    }
    assert!(!linux.contains(&"BRIDGEVM_VIRTIO_CONSOLE_TEST"));
}

#[test]
fn the_agent_console_surface_appears_only_when_asked_for() {
    let (disk, vars) = scratch("agent");
    let manifest = manifest_for(&disk, &vars);
    let launch = HelperLaunch {
        helper: "/bin/true".into(),
        firmware_code: "/fw/code.fd".into(),
        watchdog_ms: Some(700_000),
        agent_control: Some("/run/agent.ctl".into()),
        surfaces: None,
        tpm: None,
    };
    let env = helper_env(&manifest, &launch);
    let get = |k: &str| {
        env.iter()
            .find(|(name, _)| *name == k)
            .map(|(_, v)| v.clone())
            .unwrap_or_else(|| panic!("{k} missing"))
    };
    assert_eq!(get("BRIDGEVM_VIRTIO_CONSOLE_CTL"), "/run/agent.ctl");
    assert_eq!(get("BRIDGEVM_VIRTIO_CONSOLE_SERVICE"), "1");
    // The service timeout follows the watchdog: the agent outliving the
    // boot deadline would keep a dead boot looking alive.
    assert_eq!(get("BRIDGEVM_VIRTIO_CONSOLE_TEST_TIMEOUT_MS"), "700000");
    assert_eq!(env.len(), 16, "agent console + headless xhci-off");
    let _ = std::fs::remove_file(&disk);
    let _ = std::fs::remove_file(&vars);
}

#[test]
fn the_app_surfaces_reproduce_the_wrapper_device_shape() {
    let (disk, vars) = scratch("surfaces");
    let manifest = manifest_for(&disk, &vars);
    let mut launch = HelperLaunch {
        helper: "/bin/true".into(),
        firmware_code: "/fw/code.fd".into(),
        watchdog_ms: Some(600_000),
        agent_control: None,
        surfaces: Some(DeviceSurfaces {
            evidence_dir: "/ev".into(),
            display_export_ms: 100,
            input_control: Some("/ev/input.ctl".into()),
            virtio_gpu_3d: Some(GpuSurface {
                device_id: None,
                stack: VenusStack::bundled(Path::new("/BridgeVM.app/Contents")),
            }),
            virtio_gpu_2d: false,
            nvme_buffered_io: true,
            nvme_durable_flush: false,
            guest_resolution: None,
            display_refresh_hz: None,
            clipboard_sync: true,
            share: Some(ShareSurface {
                host_dir: "/host/share::work".into(),
                guest_dir: "C:\\BVShare".to_string(),
                to_windows_only: false,
                extra_copies: vec![[
                    "/work/참고::A".into(),
                    "C:\\BridgeVM Copies\\참고--A".into(),
                ]],
                interval_ms: 2000,
                max_kb: 65536,
            }),
            virtio_net: true,
            net_forwards: Vec::new(),
            hda_audio: true,
            hda_microphone: false,
            gamepad: true,
            camera_app_pid: Some(711),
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
        }),
        tpm: None,
    };
    let env = helper_env(&manifest, &launch);
    let get = |k: &str| {
        env.iter()
            .find(|(name, _)| *name == k)
            .map(|(_, v)| v.clone())
            .unwrap_or_else(|| panic!("{k} missing"))
    };
    assert_eq!(get("BRIDGEVM_RAMFB_DUMP_DIR"), "/ev/ramfb");
    assert_eq!(get("BRIDGEVM_DISPLAY_EXPORT_FB"), "/ev/display.fb");
    // PPM stays off: it checksums and rewrites a frame per interval, unread.
    assert!(!env.iter().any(|(k, _)| *k == "BRIDGEVM_DISPLAY_EXPORT_PPM"));
    assert_eq!(get("BRIDGEVM_DISPLAY_EXPORT_MS"), "100");
    // Input present means xHCI stays ON: no BRIDGEVM_DISABLE_XHCI.
    assert_eq!(get("BRIDGEVM_INPUT_CONTROL"), "/ev/input.ctl");
    assert!(!env.iter().any(|(k, _)| *k == "BRIDGEVM_DISABLE_XHCI"));
    assert_eq!(get("BRIDGEVM_VIRTIO_GPU_HOSTMEM_MIB"), "512");
    // Clipboard, share, net, audio: the wrapper's exact contract.
    assert_eq!(get("BRIDGEVM_VIRTIO_CONSOLE_CLIPSYNC"), "1");
    // Colons are legal Mac filename characters. Never share the prefix /host/share instead.
    assert_eq!(
        get("BRIDGEVM_VIRTIO_CONSOLE_SHARE_HOST"),
        "/host/share::work"
    );
    assert_eq!(get("BRIDGEVM_VIRTIO_CONSOLE_SHARE_GUEST"), "C:\\BVShare");
    assert!(!env
        .iter()
        .any(|(k, _)| *k == "BRIDGEVM_VIRTIO_CONSOLE_SHARE"));
    assert_eq!(get("BRIDGEVM_VIRTIO_CONSOLE_SHARE_MS"), "2000");
    assert_eq!(get("BRIDGEVM_VIRTIO_CONSOLE_SHARE_MAX_KB"), "65536");
    assert_eq!(get("BRIDGEVM_HDA_COREAUDIO"), "1");
    assert_eq!(get("BRIDGEVM_USB_GAMEPAD"), "1");
    assert_eq!(get("BRIDGEVM_USB_CAMERA_APP_PID"), "711");
    assert_eq!(get("BRIDGEVM_NVME_BUFFERED_IO"), "1");
    // The threaded renderer the driver was proven on; the probe's async
    // scanout default stays. Readback keeps the display-export cadence: a zero
    // interval would mean uncapped readback, not disabled readback.
    for lab_only in [
        "BRIDGEVM_VIRTIO_GPU_DIRECT_RENDERER",
        "BRIDGEVM_VIRTIO_GPU_ASYNC_SCANOUT",
        "BRIDGEVM_VIRTIO_GPU_IOSURFACE_SCANOUT",
    ] {
        assert!(!env.iter().any(|(k, _)| *k == lab_only), "{lab_only}");
    }
    let readbacks: Vec<&str> = env
        .iter()
        .filter(|(k, _)| *k == "BRIDGEVM_VIRTIO_GPU_SCANOUT_READBACK_MS")
        .map(|(_, v)| v.as_str())
        .collect();
    assert_eq!(readbacks, vec!["100"]);
    let surfaces = launch.surfaces.as_mut().unwrap();
    surfaces.share.as_mut().unwrap().to_windows_only = true;
    let env = helper_env(&manifest, &launch);
    assert!(env.contains(&(
        "BRIDGEVM_VIRTIO_CONSOLE_SHARE_TO_WINDOWS",
        "/host/share::work".into()
    )));
    assert!(env.contains(&(
        "BRIDGEVM_VIRTIO_CONSOLE_COPY_FOLDERS",
        r#"[["/work/참고::A","C:\\BridgeVM Copies\\참고--A"]]"#.into()
    )));
    assert!(!env.iter().any(|(k, _)| matches!(
        *k,
        "BRIDGEVM_VIRTIO_CONSOLE_SHARE_HOST" | "BRIDGEVM_VIRTIO_CONSOLE_SHARE"
    )));
    let _ = std::fs::remove_file(&disk);
    let _ = std::fs::remove_file(&vars);
}

#[test]
fn surfaced_spawns_append_to_the_run_log_across_generations() {
    let (disk, vars) = scratch("runlog");
    let manifest = manifest_for(&disk, &vars);
    let dir = std::env::temp_dir().join(format!("bv-vmproc-ev-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let launch = HelperLaunch {
        helper: "/bin/echo".into(),
        firmware_code: "/fw/code.fd".into(),
        watchdog_ms: Some(1000),
        agent_control: None,
        surfaces: Some(DeviceSurfaces {
            evidence_dir: dir.clone(),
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
            host_diagnostic_stop: false,
            guest_tools: None,
            data_disks: Vec::new(),
            suspend_state: None,
            rollback_dir: None,
            second_display: false,
            linux_guest: false,
            nested_virtualization: false,
            installer_iso: None,
        }),
        tpm: None,
    };
    // Each generation echoes its number; both lines must survive in order
    // (append, not truncate) because the app tails this file across resets.
    for generation in 0..2 {
        let mut child = spawn_helper(&manifest, &launch, generation).unwrap();
        assert!(child.wait().unwrap().success());
    }
    let log = std::fs::read_to_string(dir.join("run.log")).expect("the app's tail target");
    assert_eq!(log, "\n\n", "two echo generations, appended not truncated");
    let _ = std::fs::remove_dir_all(&dir);
    let _ = std::fs::remove_file(&disk);
    let _ = std::fs::remove_file(&vars);
}

#[test]
fn no_watchdog_is_the_app_mode_and_disables_rather_than_zeroes() {
    let (disk, vars) = scratch("nowd");
    let manifest = manifest_for(&disk, &vars);
    let launch = HelperLaunch {
        helper: "/bin/true".into(),
        firmware_code: "/fw/code.fd".into(),
        watchdog_ms: None,
        agent_control: Some("/run/agent.ctl".into()),
        surfaces: None,
        tpm: None,
    };
    let env = helper_env(&manifest, &launch);
    let get = |k: &str| {
        env.iter()
            .find(|(name, _)| *name == k)
            .map(|(_, v)| v.clone())
            .unwrap_or_else(|| panic!("{k} missing"))
    };
    assert_eq!(get("BRIDGEVM_BOOT_PROBE_WATCHDOG_DISABLED"), "1");
    assert!(
        !env.iter()
            .any(|(k, _)| *k == "BRIDGEVM_BOOT_PROBE_WATCHDOG_MS"),
        "disabled means absent, not zero -- zero would be a 0ms watchdog"
    );
    // The agent service still gets a real budget (the wrapper's day).
    assert_eq!(get("BRIDGEVM_VIRTIO_CONSOLE_TEST_TIMEOUT_MS"), "86400000");
    let _ = std::fs::remove_file(&disk);
    let _ = std::fs::remove_file(&vars);
}

#[test]
fn experimental_3d_is_venus_at_1050_with_the_bundled_stack_and_no_trace() {
    let (disk, vars) = scratch("venus");
    let manifest = manifest_for(&disk, &vars);
    let contents = Path::new("/Applications/BridgeVM.app/Contents");
    let surfaces = DeviceSurfaces {
        evidence_dir: "/ev".into(),
        display_export_ms: 100,
        input_control: None,
        virtio_gpu_3d: Some(GpuSurface {
            device_id: Some("1050".to_string()),
            stack: VenusStack::bundled(contents),
        }),
        virtio_gpu_2d: false,
        nvme_buffered_io: true,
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
        host_diagnostic_stop: false,
        guest_tools: None,
        data_disks: Vec::new(),
        suspend_state: None,
        rollback_dir: None,
        second_display: false,
        linux_guest: false,
        nested_virtualization: false,
        installer_iso: None,
    };
    let launch = |surfaces| HelperLaunch {
        helper: "/bin/true".into(),
        firmware_code: "/fw/code.fd".into(),
        watchdog_ms: None,
        agent_control: None,
        surfaces: Some(surfaces),
        tpm: None,
    };
    let env = helper_env(&manifest, &launch(surfaces));
    let get = |k: &str| {
        env.iter()
            .find(|(name, _)| *name == k)
            .map(|(_, v)| v.clone())
            .unwrap_or_else(|| panic!("{k} missing"))
    };
    let app = "/Applications/BridgeVM.app/Contents";
    assert_eq!(get("BRIDGEVM_VIRTIO_GPU_PCI_DEVICE_ID"), "0x1050");
    assert_eq!(
        get("RENDER_SERVER_EXEC_PATH"),
        format!("{app}/Helpers/virgl_render_server")
    );
    // The pinned renderer finds MoltenVK through the ICD file; nothing reads
    // the old patch's BRIDGEVM_VULKAN_LIB.
    assert!(!env.iter().any(|(k, _)| *k == "BRIDGEVM_VULKAN_LIB"));
    assert_eq!(
        get("VK_ICD_FILENAMES"),
        format!("{app}/Resources/vulkan/icd.d/MoltenVK_icd.json")
    );
    assert_eq!(get("NPT_BACKEND"), "dxmt");
    let dxmt = format!("{app}/Frameworks/libdxmt-native.dylib");
    assert_eq!(get("NPT_D3D11_LIBRARY_PATH"), dxmt);
    assert_eq!(get("NPT_DXGI_LIBRARY_PATH"), dxmt);
    // No _dxmt.log in the helper's working directory, the app's Contents/Resources.
    assert_eq!(get("DXMT_LOG_PATH"), "none");
    assert!(!env
        .iter()
        .any(|(k, _)| *k == "BRIDGEVM_VIRTIO_GPU_3D_BIND_ID"));
    assert!(
        !env.iter().any(|(_, v)| v.contains("/opt/homebrew")),
        "the product path never reaches for a Homebrew install"
    );
    assert!(
        !env.iter()
            .any(|(k, _)| *k == "BRIDGEVM_VIRTIO_GPU_TRACE_JSONL"),
        "the product records no command trace"
    );
    let _ = std::fs::remove_file(&disk);
    let _ = std::fs::remove_file(&vars);
}

#[test]
fn the_3d_stack_comes_from_the_runners_bundle_or_else_a_development_prefix() {
    let root = std::env::temp_dir().join(format!("bv-venus-stack-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    let contents = root.join("BridgeVM.app/Contents");
    let runner = contents.join("Resources/target/release/hvf-runner");
    let prefix = root.join("prefix");
    let create = |stack: &VenusStack| {
        for path in [
            &stack.render_server,
            &stack.dxmt,
            &stack.moltenvk,
            &stack.icd,
        ] {
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, b"x").unwrap();
        }
    };
    let bundled = VenusStack::bundled(&contents);
    let dev = VenusStack::prefix(&prefix);
    create(&dev);
    // A bundle without the stack stays without it: no reach into a dev prefix.
    assert_eq!(VenusStack::find(&runner, Some(&prefix)), None);
    create(&bundled);
    assert_eq!(
        VenusStack::find(&runner, Some(&prefix)),
        Some(bundled.clone())
    );
    // One missing file is no stack: the VM starts with its normal display.
    std::fs::remove_file(&bundled.icd).unwrap();
    assert_eq!(VenusStack::find(&runner, Some(&prefix)), None);
    // A development runner uses the prefix, and nothing without one.
    let dev_runner = root.join("src/target/release/hvf-runner");
    assert_eq!(VenusStack::find(&dev_runner, Some(&prefix)), Some(dev));
    assert_eq!(VenusStack::find(&dev_runner, None), None);
    let _ = std::fs::remove_dir_all(&root);
}
