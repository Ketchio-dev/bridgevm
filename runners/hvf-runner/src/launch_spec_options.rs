//! One launch configuration builder shared by legacy and owned wire modes.
use bridgevm_hvf_runtime::{
    AgentUpdateSurface, DeviceSurfaces, GpuSurface, HelperLaunch, ShareSurface, VenusStack,
};
use std::path::{Path, PathBuf};

/// The 3D device, when asked for and the host 3D stack is there: the app
/// bundle's, or for a development runner the wrapper's prefix. Without it the
/// VM starts with its normal display instead of a 3D device that cannot draw.
fn gpu_surface(args: &crate::Args, runner: &Path, dev_prefix: Option<&Path>) -> Option<GpuSurface> {
    if !args.virtio_gpu_3d {
        return None;
    }
    let Some(stack) = VenusStack::find(runner, dev_prefix) else {
        eprintln!("hvf-runner: this copy of BridgeVM doesn't include 3D graphics, so Windows starts with the standard display.");
        return None;
    };
    Some(GpuSurface {
        device_id: args.virtio_gpu_device_id.clone(),
        stack,
        trace_jsonl: args.gpu_trace.clone(),
    })
}

/// scripts/run-hvf-windows-installed-boot-runner.sh's prefix.
fn dev_prefix() -> Option<PathBuf> {
    let var = |name| {
        std::env::var_os(name)
            .filter(|value| !value.is_empty())
            .map(PathBuf::from)
    };
    var("BRIDGEVM_VENUS_PREFIX")
        .or_else(|| var("BRIDGEVM_3D_DIR").map(|dir| dir.join("prefix")))
        .or_else(|| var("HOME").map(|home| home.join("BridgeVM/3d/prefix")))
}

pub(super) fn build(args: &crate::Args, helper: &Path) -> HelperLaunch {
    let firmware = args
        .typed
        .helper_firmware
        .clone()
        .unwrap_or_else(super::default_firmware_code);
    let evidence = args.typed.helper_evidence_dir.as_ref();
    HelperLaunch {
        helper: helper.to_path_buf(),
        firmware_code: firmware,
        watchdog_ms: args.watchdog_ms,
        agent_control: args.typed.helper_agent_control.clone(),
        surfaces: evidence.map(|dir| DeviceSurfaces {
            evidence_dir: dir.clone(),
            display_export_ms: 100,
            input_control: Some(dir.join("input.ctl")),
            virtio_gpu_3d: std::env::current_exe()
                .and_then(|exe| exe.canonicalize())
                .ok()
                .and_then(|runner| gpu_surface(args, &runner, dev_prefix().as_deref())),
            virtio_gpu_2d: args.virtio_gpu,
            nvme_buffered_io: args.nvme_buffered_io,
            nvme_durable_flush: args.nvme_durable_flush,
            guest_resolution: args.guest_resolution.clone(),
            display_refresh_hz: args.typed.helper_display_refresh_hz,
            clipboard_sync: args.agent_clipboard_sync,
            share: args
                .agent_share_host
                .as_ref()
                .zip(args.agent_share_guest.as_ref())
                .map(|(host, guest)| ShareSurface {
                    host_dir: host.clone(),
                    guest_dir: guest.clone(),
                    interval_ms: args.agent_share_ms.unwrap_or(2000),
                    max_kb: args.agent_share_max_kb.unwrap_or(65536),
                }),
            virtio_net: args.virtio_net,
            net_forwards: args.net_forwards.clone(),
            hda_audio: args.typed.helper_hda,
            hda_microphone: args.typed.helper_hda_microphone,
            // clap requires the marker and the session with the folder.
            agent_update: match &args.typed {
                crate::launch_spec::LaunchSpecArgs {
                    helper_agent_update: Some(dir),
                    helper_agent_update_marker: Some(marker),
                    helper_agent_update_session: Some(session),
                    ..
                } => Some(AgentUpdateSurface {
                    dir: dir.clone(),
                    marker: marker.clone(),
                    session: session.clone(),
                }),
                _ => None,
            },
            guest_tools: args.typed.helper_guest_tools.clone(),
            data_disks: args.typed.helper_data_disks.clone(),
            suspend_state: args.typed.helper_suspend_state.clone(),
            rollback_dir: args.typed.helper_rollback_dir.clone(),
            second_display: args.typed.helper_second_display,
            host_diagnostic_stop: args.typed.helper_host_diagnostic_stop,
        }),
        swtpm_sockets: None,
    }
}

#[cfg(test)]
mod tests {
    use clap::Parser;
    use std::path::Path;

    fn surfaces(gpu_flags: &[&str]) -> bridgevm_hvf_runtime::DeviceSurfaces {
        let mut argv = vec!["hvf-runner", "--launch-spec", "m.json", "--helper", "p"];
        argv.extend(["--helper-evidence-dir", "/ev"]);
        argv.extend(gpu_flags);
        let args = crate::Args::try_parse_from(argv).unwrap();
        super::build(&args, Path::new("p")).surfaces.unwrap()
    }

    #[test]
    fn the_owned_launch_accepts_a_disposable_tools_volume() {
        let args = crate::Args::try_parse_from([
            "hvf-runner",
            "--launch-spec",
            "m.json",
            "--helper",
            "p",
            "--helper-evidence-dir",
            "/ev",
            "--helper-guest-tools",
            "/tools.raw",
        ]);
        assert!(
            args.is_ok(),
            "the typed product path must accept the tools image"
        );
        let launch = super::build(&args.unwrap(), Path::new("p"));
        assert_eq!(
            launch.surfaces.unwrap().guest_tools.unwrap(),
            Path::new("/tools.raw")
        );
    }

    #[test]
    fn the_owned_launch_carries_the_port_forwards() {
        assert!(surfaces(&[]).net_forwards.is_empty());
        let forwards = &[
            "--virtio-net",
            "--net-forward",
            "8080:80",
            "--net-forward",
            "2222:22",
        ];
        assert_eq!(surfaces(forwards).net_forwards, [(8080, 80), (2222, 22)]);
        let mut argv = vec!["hvf-runner", "--launch-spec", "m.json", "--helper", "p"];
        argv.extend(["--net-forward", "80"]);
        assert!(crate::Args::try_parse_from(argv).is_err());
    }

    #[test]
    fn the_owned_launch_carries_the_mac_screens_refresh_rate() {
        assert_eq!(surfaces(&[]).display_refresh_hz, None);
        let rate = surfaces(&["--virtio-gpu", "--helper-display-refresh-hz", "60"]);
        assert_eq!(rate.display_refresh_hz, Some(60));
    }

    #[test]
    fn the_owned_launch_carries_the_microphone_setting() {
        assert!(!surfaces(&["--helper-hda"]).hda_microphone);
        let on = surfaces(&["--helper-hda", "--helper-hda-microphone"]);
        assert!(on.hda_audio && on.hda_microphone);
    }

    #[test]
    fn the_owned_launch_carries_the_2d_display_device() {
        assert!(!surfaces(&[]).virtio_gpu_2d);
        let two_d = surfaces(&["--virtio-gpu"]);
        assert!(two_d.virtio_gpu_2d);
        assert!(two_d.virtio_gpu_3d.is_none() && !two_d.second_display);
        assert!(surfaces(&["--virtio-gpu", "--helper-second-display"]).second_display);
    }

    /// 3D takes the stack beside the runner, and the trace only when asked for;
    /// without the stack the VM keeps its normal display.
    #[test]
    fn experimental_3d_needs_the_bundled_stack_and_traces_only_on_request() {
        let root = std::env::temp_dir().join(format!("bv-runner-3d-{}", std::process::id()));
        let contents = root.join("BridgeVM.app/Contents");
        let runner = contents.join("Resources/target/release/hvf-runner");
        let parse = |flags: &[&str]| {
            let mut argv = vec!["hvf-runner", "--launch-spec", "m.json", "--helper", "p"];
            argv.extend(flags);
            crate::Args::try_parse_from(argv).unwrap()
        };
        let three_d = parse(&["--virtio-gpu-3d", "--virtio-gpu-device-id", "1050"]);
        let _ = std::fs::remove_dir_all(&root);
        assert!(
            super::gpu_surface(&three_d, &runner, None).is_none(),
            "no stack, no 3D device"
        );
        let stack = bridgevm_hvf_runtime::VenusStack::bundled(&contents);
        for path in [
            &stack.render_server,
            &stack.dxmt,
            &stack.moltenvk,
            &stack.icd,
        ] {
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, b"x").unwrap();
        }
        let gpu = super::gpu_surface(&three_d, &runner, None).unwrap();
        assert_eq!(gpu.stack, stack);
        assert_eq!(gpu.device_id.as_deref(), Some("1050"));
        assert!(gpu.trace_jsonl.is_none());
        let traced = parse(&["--virtio-gpu-3d", "--gpu-trace", "/ev/gpu.jsonl"]);
        let gpu = super::gpu_surface(&traced, &runner, None).unwrap();
        assert_eq!(gpu.trace_jsonl.as_deref(), Some(Path::new("/ev/gpu.jsonl")));
        assert!(super::gpu_surface(&parse(&[]), &runner, None).is_none());
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn the_owned_launch_carries_the_guest_tools_update() {
        assert!(surfaces(&[]).agent_update.is_none());
        let update = surfaces(&[
            "--helper-agent-update",
            "/app/scripts/win-assets",
            "--helper-agent-update-marker",
            "/vm/metadata/agent-update.json",
            "--helper-agent-update-session",
            "s-1",
        ])
        .agent_update
        .unwrap();
        assert_eq!(update.dir, Path::new("/app/scripts/win-assets"));
        assert_eq!(update.marker, Path::new("/vm/metadata/agent-update.json"));
        assert_eq!(update.session, "s-1");
        let argv = ["hvf-runner", "--launch-spec", "m.json", "--helper", "p"];
        let partial = argv.iter().chain(&["--helper-agent-update", "/app"]);
        assert!(
            crate::Args::try_parse_from(partial).is_err(),
            "marker and session are required"
        );
    }
}
