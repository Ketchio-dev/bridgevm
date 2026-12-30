//! Builds the helper's launch configuration from the runner's arguments.
use bridgevm_hvf_runtime::{
    AgentUpdateSurface, DeviceSurfaces, GpuSurface, HelperLaunch, ShareSurface, TpmState,
    VenusStack,
};
use std::path::{Path, PathBuf};

/// The 3D device, when asked for and the host 3D stack is there: the app
/// bundle's, or for a development runner the default build prefix. Without it the
/// VM starts with its normal display instead of a 3D device that cannot draw.
fn gpu_surface(args: &crate::Args, runner: &Path, dev_prefix: Option<&Path>) -> Option<GpuSurface> {
    if !args.virtio_gpu_3d {
        return None;
    }
    let Some(stack) = VenusStack::find(runner, dev_prefix) else {
        bridgevm_hvf_runtime::report(format_args!("hvf-runner: this copy of BridgeVM doesn't include 3D graphics, so Windows starts with the standard display."));
        return None;
    };
    Some(GpuSurface {
        device_id: args.virtio_gpu_device_id.clone(),
        stack,
    })
}

/// scripts/build-3d-host-stack.sh's default prefix.
fn dev_prefix() -> Option<PathBuf> {
    std::env::var_os("HOME").map(|home| Path::new(&home).join("BridgeVM/3d/prefix"))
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
                .or(args.agent_share_to_windows.as_ref())
                .zip(args.agent_share_guest.as_ref())
                .map(|(host, guest)| ShareSurface {
                    host_dir: host.clone(),
                    guest_dir: guest.clone(),
                    to_windows_only: args.agent_share_to_windows.is_some(),
                    extra_copies: args
                        .agent_copy_folder
                        .chunks_exact(2)
                        .map(|pair| [pair[0].clone(), pair[1].clone()])
                        .collect(),
                    interval_ms: args.agent_share_ms.unwrap_or(2000),
                    max_kb: args.agent_share_max_kb.unwrap_or(65536),
                }),
            virtio_net: args.virtio_net,
            net_forwards: args.net_forwards.clone(),
            hda_audio: args.typed.helper_hda,
            hda_microphone: args.typed.helper_hda_microphone,
            gamepad: args.typed.helper_gamepad,
            camera_app_pid: args.typed.helper_camera_app,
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
            linux_guest: args.typed.helper_linux_guest,
            nested_virtualization: args.typed.helper_nested_virtualization,
            installer_iso: args.typed.helper_installer_iso.clone(),
            host_diagnostic_stop: args.typed.helper_host_diagnostic_stop,
        }),
        // The caller reads the key into it.
        tpm: (args.typed.helper_vtpm_state.clone()).map(|dir| TpmState { dir, key: None }),
    }
}

#[cfg(test)]
mod tests {
    use clap::Parser;
    use std::path::Path;

    fn parse(flags: &[&str]) -> Result<crate::Args, clap::Error> {
        let mut argv = vec!["hvf-runner", "--launch-spec", "m.json", "--helper", "p"];
        argv.extend(["--helper-evidence-dir", "/ev", "--owned-runtime-stdio"]);
        argv.extend(flags);
        crate::Args::try_parse_from(argv)
    }

    fn surfaces(flags: &[&str]) -> bridgevm_hvf_runtime::DeviceSurfaces {
        super::build(&parse(flags).unwrap(), Path::new("p"))
            .surfaces
            .unwrap()
    }

    #[test]
    fn the_launch_carries_each_device_setting() {
        let off = surfaces(&[]);
        assert!(off.net_forwards.is_empty() && off.display_refresh_hz.is_none());
        assert!(!off.virtio_gpu_2d && !off.second_display && off.guest_tools.is_none());
        assert!(!surfaces(&["--helper-hda"]).hda_microphone);
        assert!(!off.gamepad);
        assert_eq!(off.camera_app_pid, None);

        let mut flags = vec!["--virtio-net", "--net-forward", "8080:80"];
        flags.extend(["--net-forward", "2222:22", "--virtio-gpu"]);
        flags.extend([
            "--helper-display-refresh-hz",
            "60",
            "--helper-second-display",
        ]);
        flags.extend([
            "--helper-hda",
            "--helper-hda-microphone",
            "--helper-gamepad",
            "--helper-camera-app",
            "231",
        ]);
        flags.extend(["--helper-guest-tools", "/tools.raw"]);
        let on = surfaces(&flags);
        assert_eq!(on.net_forwards, [(8080, 80), (2222, 22)]);
        assert_eq!(on.display_refresh_hz, Some(60));
        assert!(on.hda_audio && on.hda_microphone);
        assert!(on.gamepad);
        assert_eq!(on.camera_app_pid, Some(231));
        assert!(on.virtio_gpu_2d && on.virtio_gpu_3d.is_none() && on.second_display);
        assert_eq!(on.guest_tools.as_deref(), Some(Path::new("/tools.raw")));
        assert!(parse(&["--virtio-net", "--net-forward", "80"]).is_err());
        assert!(!on.linux_guest);
        assert!(!on.nested_virtualization);
        let mut linux = vec![
            "--virtio-gpu",
            "--helper-linux-guest",
            "--helper-nested-virtualization",
        ];
        linux.extend(["--helper-installer-iso", "/linux.iso"]);
        let linux = surfaces(&linux);
        assert!(linux.linux_guest && linux.nested_virtualization);
        // The app names one display: with 3D on, only the 3D one.
        assert!(parse(&["--virtio-gpu-3d", "--helper-linux-guest"]).is_ok());
        assert_eq!(
            linux.installer_iso.as_deref(),
            Some(Path::new("/linux.iso"))
        );
    }

    /// 3D takes the stack beside the runner; without it the VM keeps its normal display.
    #[test]
    fn experimental_3d_needs_the_bundled_stack() {
        let root = std::env::temp_dir().join(format!("bv-runner-3d-{}", std::process::id()));
        let contents = root.join("BridgeVM.app/Contents");
        let runner = contents.join("Resources/target/release/hvf-runner");
        let three_d = parse(&["--virtio-gpu-3d", "--virtio-gpu-device-id", "1050"]).unwrap();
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
        assert!(super::gpu_surface(&parse(&[]).unwrap(), &runner, None).is_none());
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
        assert!(
            parse(&["--helper-agent-update", "/app"]).is_err(),
            "marker and session are required"
        );
    }
}
