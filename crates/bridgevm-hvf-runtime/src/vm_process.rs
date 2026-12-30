//! Spawning the VM helper process from a validated manifest -- no shell.
//!
//! The wrapper script builds the helper's environment from CLI flags and
//! scrubs inherited `BRIDGEVM_*` as a policy boundary. The product runtime
//! goes further: `env_clear()` plus an explicit allowlist derived only from
//! the parsed manifest and the host launch facts, so the helper's entire
//! configuration is this function's return value. Product mode always sets
//! `BRIDGEVM_EXIT_ON_RESET=1` -- in-process reboot is diagnostic-only
//! (PLAN.md R1); a guest SYSTEM_RESET must end the process for recreation.

use crate::manifest::LaunchManifest;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
#[path = "vm_process_surfaces.rs"]
mod surfaces;

/// Host facts a launch needs beyond the manifest: which helper binary,
/// which firmware code image, how long a boot may stall, and (optionally)
/// the agent console control file through which the host drives the guest.
pub struct HelperLaunch {
    pub helper: PathBuf,
    pub firmware_code: PathBuf,
    /// Per-boot diagnostic watchdog. None is the app's normal mode: the VM
    /// stays up until the guest or the user asks otherwise.
    pub watchdog_ms: Option<u64>,
    /// When set, the helper runs the resident agent console service and
    /// reads guest commands appended to this file. This is how a supervisor
    /// asks the guest for a reset without any shell in between.
    pub agent_control: Option<PathBuf>,
    /// The app-facing device surfaces; None boots headless (soak mode).
    pub surfaces: Option<DeviceSurfaces>,
    /// The VM's TPM; None for a VM without one.
    pub tpm: Option<TpmState>,
}

/// The TPM's state directory, and the 32-byte key of its encrypted state. Every
/// helper generation gets the key over its standard input; it never enters
/// arguments, the environment or a file, and is cleared when the run ends.
pub struct TpmState {
    pub dir: PathBuf,
    pub key: Option<Vec<u8>>,
}

impl Drop for TpmState {
    fn drop(&mut self) {
        if let Some(key) = self.key.as_mut() {
            key.fill(0);
        }
    }
}

/// What the product app wires beyond bare boot: display out, input in,
/// and (when the guest image carries the driver) a virtio-gpu, 2D or 3D.
///
/// These mirror the wrapper script's flags -- same env contract, same
/// defaults -- so a boot through the typed path presents the same device
/// shape the evidence gates validated. 3D differs: it takes its host stack
/// from the app bundle.
pub struct DeviceSurfaces {
    /// Directory for ramfb dumps and display exports.
    /// The helper's stdout/stderr also land here as `run.log`, appended
    /// across generations, which is the transcript the app tails.
    pub evidence_dir: PathBuf,
    /// Milliseconds between display exports (the app's screen poll rate).
    pub display_export_ms: u64,
    /// xHCI keyboard/pointer plus the live-input control file.
    pub input_control: Option<PathBuf>,
    /// The user's experimental 3D: virtio-gpu over the Venus protocol, with
    /// the host 3D stack it needs.
    pub virtio_gpu_3d: Option<GpuSurface>,
    /// The 2D virtio-gpu display device (PCI 1AF4:1050) for a guest with the
    /// signed virtio-win display driver. `virtio_gpu_3d` wins when both are set.
    pub virtio_gpu_2d: bool,
    /// Buffered NVMe I/O (the app ships it on).
    pub nvme_buffered_io: bool,
    /// The user's opt-in durable disk writes: every guest flush waits for `F_FULLFSYNC`.
    pub nvme_durable_flush: bool,
    /// The user's Windows display resolution (`WxH`); None lets the VMM keep the
    /// firmware's resolution or add its 1280x800 default.
    pub guest_resolution: Option<String>,
    /// The refresh rate of the Mac screen the VM window opens on, which the
    /// virtio-gpu EDID advertises; None keeps the VMM's 120 Hz.
    pub display_refresh_hz: Option<u32>,
    /// Host<->guest clipboard sync over the agent console.
    pub clipboard_sync: bool,
    /// Folder share over the agent console (host dir -> guest dir).
    pub share: Option<ShareSurface>,
    /// virtio-net with the NAT backend.
    pub virtio_net: bool,
    /// The NAT's inbound TCP port forwards, (host port, guest port): host
    /// 127.0.0.1 only. Only with `virtio_net`.
    pub net_forwards: Vec<(u16, u16)>,
    /// Intel HDA audio played through CoreAudio.
    pub hda_audio: bool,
    /// The user's opt-in: the guest microphone records the Mac's default input
    /// while the guest captures. Only with `hda_audio`; otherwise it records silence.
    pub hda_microphone: bool,
    /// A third HID interface on the USB input device.
    pub gamepad: bool,
    /// The virtual camera starts black. Only the Mac app can send video.
    pub camera_app_pid: Option<i32>,
    /// Installs the app's copy of the guest agent over an older one.
    pub agent_update: Option<AgentUpdateSurface>,
    /// App-owned tools image, never opened writable by the helper.
    pub guest_tools: Option<PathBuf>,
    /// The user's raw data disks, in the order Windows numbers them.
    pub data_disks: Vec<PathBuf>,
    /// The VM's suspend file: written by a suspend, continued and removed by the next start.
    pub suspend_state: Option<PathBuf>,
    /// Rollback mode: where this session's copies of the disk and UEFI variables live.
    pub rollback_dir: Option<PathBuf>,
    /// A second 2D virtio-gpu, drawing to `display2.fb` in the evidence directory.
    pub second_display: bool,
    /// A Linux guest: one virtio-gpu display from the firmware on, and the
    /// probe's Linux keyboard and pointer input.
    pub linux_guest: bool,
    /// Allow Linux to use EL2 on supported Macs. Off for Windows.
    pub nested_virtualization: bool,
    /// A Linux installer ISO, read-only: it starts only while the disk has
    /// nothing to start, so the installed system boots with it still there.
    pub installer_iso: Option<PathBuf>,
    /// Only a validated typed E2E launch may enable a fixed host stop request.
    pub host_diagnostic_stop: bool,
}

/// The 3D GPU: its PCI identity, and host stack.
pub struct GpuSurface {
    /// Explicit PCI device id (hex, no 0x -- "1050"/"10F7"); None binds the
    /// probe's default 3D identity.
    pub device_id: Option<String>,
    pub stack: VenusStack,
}

/// What the renderer needs on the host for Venus (Vulkan) and Neptune
/// (Direct3D forwarding): the render server it spawns, DXMT (Direct3D 11 on
/// Metal), MoltenVK and the Vulkan ICD file that names MoltenVK.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VenusStack {
    pub render_server: PathBuf,
    pub dxmt: PathBuf,
    pub moltenvk: PathBuf,
    pub icd: PathBuf,
}

impl VenusStack {
    /// The app bundle's copy; `contents` is `BridgeVM.app/Contents`.
    pub fn bundled(contents: &Path) -> Self {
        Self {
            render_server: contents.join("Helpers/virgl_render_server"),
            dxmt: contents.join("Frameworks/libdxmt-native.dylib"),
            moltenvk: contents.join("Frameworks/libMoltenVK.dylib"),
            icd: contents.join("Resources/vulkan/icd.d/MoltenVK_icd.json"),
        }
    }

    /// A development install prefix (bin, lib, libexec, share).
    pub fn prefix(prefix: &Path) -> Self {
        Self {
            render_server: prefix.join("libexec/virgl_render_server"),
            dxmt: prefix.join("lib/libdxmt-native.dylib"),
            moltenvk: prefix.join("lib/libMoltenVK.dylib"),
            icd: prefix.join("share/vulkan/icd.d/MoltenVK_icd.json"),
        }
    }

    /// The bundle's stack when `runner` is the app's
    /// `Contents/Resources/target/release/hvf-runner`, otherwise `dev_prefix`'s;
    /// None unless every file is there, since a 3D device without them
    /// cannot draw. A bundled runner never looks outside its bundle.
    pub fn find(runner: &Path, dev_prefix: Option<&Path>) -> Option<Self> {
        let resources = runner.ancestors().nth(3);
        let contents = runner.ancestors().nth(4);
        let in_bundle = resources.and_then(Path::file_name) == Some("Resources".as_ref())
            && contents.and_then(Path::file_name) == Some("Contents".as_ref());
        let stack = match contents {
            Some(contents) if in_bundle => Self::bundled(contents),
            _ => Self::prefix(dev_prefix?),
        };
        [
            &stack.render_server,
            &stack.dxmt,
            &stack.moltenvk,
            &stack.icd,
        ]
        .iter()
        .all(|path| path.is_file())
        .then_some(stack)
    }
}

/// The app's agent files, the VM bundle's update record and the app session.
pub struct AgentUpdateSurface {
    pub dir: PathBuf,
    pub marker: PathBuf,
    pub session: String,
}

/// One shared folder, with the app's shipping cadence and size cap.
pub struct ShareSurface {
    pub host_dir: PathBuf,
    pub guest_dir: String,
    pub to_windows_only: bool,
    /// [Mac source, Windows destination] pairs. Never two-way, even with a writable primary.
    pub extra_copies: Vec<[String; 2]>,
    pub interval_ms: u64,
    pub max_kb: u64,
}

/// The helper's complete environment. Nothing else reaches the child.
pub fn helper_env(manifest: &LaunchManifest, launch: &HelperLaunch) -> Vec<(&'static str, String)> {
    let mut env = vec![
        ("BRIDGEVM_NVME_DISK", manifest.disk().to_string()),
        ("BRIDGEVM_NVME_DISK_WRITABLE", "1".to_string()),
        (
            "BRIDGEVM_AARCH64_UEFI_VARS",
            manifest.uefi_vars().to_string(),
        ),
        ("BRIDGEVM_AARCH64_UEFI_VARS_WRITABLE", "1".to_string()),
        (
            "BRIDGEVM_AARCH64_UEFI_CODE",
            launch.firmware_code.display().to_string(),
        ),
        ("BRIDGEVM_RAM_MIB", manifest.ram_mib().to_string()),
        ("BRIDGEVM_SMP_CPUS", manifest.vcpus().to_string()),
        ("BRIDGEVM_EXIT_ON_RESET", "1".to_string()),
    ];
    match launch.watchdog_ms {
        Some(watchdog_ms) => env.push(("BRIDGEVM_BOOT_PROBE_WATCHDOG_MS", watchdog_ms.to_string())),
        None => env.push(("BRIDGEVM_BOOT_PROBE_WATCHDOG_DISABLED", "1".to_string())),
    }
    if let Some(surfaces) = &launch.surfaces {
        env.extend(surfaces::env(surfaces));
    } else {
        env.push(("BRIDGEVM_DISABLE_XHCI", "1".to_string()));
    }
    if let Some(tpm) = &launch.tpm {
        env.push(("BRIDGEVM_TPM_STATE_DIR", tpm.dir.display().to_string()));
        if tpm.key.is_some() {
            env.push(("BRIDGEVM_TPM_KEY_STDIN", "1".to_string()));
        }
    }
    if let Some(control) = &launch.agent_control {
        env.push(("BRIDGEVM_VIRTIO_CONSOLE", "1".to_string()));
        env.push(("BRIDGEVM_VIRTIO_CONSOLE_CTL", control.display().to_string()));
        if launch
            .surfaces
            .as_ref()
            .is_some_and(|surfaces| surfaces.linux_guest)
        {
            env.push(("BRIDGEVM_QEMU_GUEST_AGENT", "1".to_string()));
            return env;
        }
        env.push(("BRIDGEVM_VIRTIO_CONSOLE_TEST", "1".to_string()));
        env.push(("BRIDGEVM_VIRTIO_CONSOLE_CMDS", "whoami".to_string()));
        env.push((
            "BRIDGEVM_VIRTIO_CONSOLE_TEST_TIMEOUT_MS",
            // The agent service follows the watchdog; unwatched runs get
            // the wrapper's no-watchdog service budget of a day.
            launch.watchdog_ms.unwrap_or(86_400_000).to_string(),
        ));
        env.push(("BRIDGEVM_VIRTIO_CONSOLE_SERVICE", "1".to_string()));
    }
    env
}

/// Spawn one helper generation: argv only, cleared environment. With
/// surfaces, stdout/stderr append to `<evidence_dir>/run.log` -- the file
/// the app tails -- so the transcript survives generations; headless runs
/// inherit stdio so boot evidence lands in the supervisor's own transcript.
pub fn spawn_helper(
    manifest: &LaunchManifest,
    launch: &HelperLaunch,
    generation: u64,
) -> std::io::Result<Child> {
    let key = launch.tpm.as_ref().and_then(|tpm| tpm.key.as_ref());
    let mut command = Command::new(&launch.helper);
    command
        .env_clear()
        .envs(
            helper_env(manifest, launch)
                .into_iter()
                .map(|(k, v)| (k.to_string(), v)),
        )
        .env("BRIDGEVM_RESET_GENERATION", generation.to_string())
        .stdin(if key.is_some() {
            Stdio::piped()
        } else {
            Stdio::null()
        });
    if let Some(surfaces) = &launch.surfaces {
        let log = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(surfaces.evidence_dir.join("run.log"))?;
        let log_err = log.try_clone()?;
        command.stdout(log).stderr(log_err);
    }
    let mut child = command.spawn()?;
    if let (Some(key), Some(mut stdin)) = (key, child.stdin.take()) {
        // A pipe takes 32 bytes at once. This fails only for a helper that is
        // already gone, which the caller's wait reports.
        let _ = stdin.write_all(key);
    }
    Ok(child)
}

#[cfg(test)]
#[path = "vm_process_tests.rs"]
mod tests;
