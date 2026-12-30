//! Everything the VM is set up from, read once at the start. The runtime
//! (bridgevm-hvf-runtime vm_process.rs) and scripts/run-hvf-windows-installed-boot.sh
//! set these variables.

use super::*;
use crate::host_power::{PowerSource, FAKE_ENV};
use bridgevm_hvf::media::{MIB, VIRTIO_GPU_3D_DRIVER_PCI_DEVICE_ID};
use bridgevm_hvf::platform_virt::{VirtPlatformDeviceConfig, VirtioNetBackendKind};
use std::ffi::OsString;

pub(crate) struct ProbeConfig {
    pub(crate) media: VirtBootMediaConfig,
    /// Read-only tools drive, attached beside the disk.
    pub(crate) guest_tools: Option<PathBuf>,
    /// The firmware starts the disk before the installer ISO.
    pub(crate) disk_boots_first: bool,
    pub(crate) nvme_unlocked_io: bool,
    /// The user's Windows display resolution, `WxH`.
    pub(crate) guest_resolution: Option<String>,
    /// The VM's suspend file, which need not exist.
    pub(crate) suspend_state: Option<PathBuf>,
    /// The console is for a Linux guest's own agent.
    pub(crate) qemu_guest_agent: bool,
    /// The Mac folder a Linux VM shares.
    pub(crate) linux_share: Option<PathBuf>,
    pub(crate) smp_cpus: u64,
    pub(crate) tpm_state_dir: Option<PathBuf>,
    pub(crate) tpm_key_stdin: bool,
    pub(crate) platform_cfg: VirtPlatformConfig,
    pub(crate) hda_coreaudio: bool,
    pub(crate) gamepad: bool,
    pub(crate) camera_app_pid: Option<i32>,
    pub(crate) virtio_gpu_3d: bool,
    /// Where the battery reading comes from; followed when the VM has one.
    pub(crate) power_source: PowerSource,
    pub(crate) ram_size: usize,
    /// `None`: the run ends only by the guest or the user.
    pub(crate) watchdog_ms: Option<u64>,
    pub(crate) reboot_plan: RebootPlan,
    pub(crate) max_exits: u64,
    pub(crate) stop_on_linux: bool,
    pub(crate) serial_out: Option<String>,
}

/// The variables, looked up by their name after `BRIDGEVM_`.
struct Vars<'a>(&'a dyn Fn(&str) -> Option<OsString>);

impl Vars<'_> {
    fn text(&self, name: &str) -> Option<String> {
        (self.0)(&format!("BRIDGEVM_{name}"))?.into_string().ok()
    }
    fn path(&self, name: &str) -> Option<PathBuf> {
        (self.0)(&format!("BRIDGEVM_{name}"))
            .filter(|path| !path.is_empty())
            .map(PathBuf::from)
    }
    fn number(&self, name: &str) -> Option<u64> {
        parse_u64(&self.text(name)?)
    }
    fn flag(&self, name: &str) -> bool {
        self.flag_or(name, false)
    }
    fn flag_or(&self, name: &str, default: bool) -> bool {
        self.text(name).and_then(|value| parse_flag(&value)).unwrap_or(default)
    }
    fn disk(&self, name: &str) -> Option<WritableMedia> {
        let write_back = self.flag(&format!("{name}_WRITABLE"));
        Some(WritableMedia::new(self.path(name)?).with_write_back(write_back))
    }
}

impl ProbeConfig {
    pub(crate) fn from_env() -> Self {
        Self::parse(&|name| std::env::var_os(name))
    }

    pub(crate) fn parse(lookup: &dyn Fn(&str) -> Option<OsString>) -> Self {
        let vars = Vars(lookup);
        let virtio_gpu_3d = vars.flag("VIRTIO_GPU_3D");
        let media = boot_media(&vars, virtio_gpu_3d);
        let smp_cpus = vars.number("SMP_CPUS").unwrap_or(1).clamp(1, machine::MAX_CPUS);
        let smp_cpus = if machine::redist_fits(smp_cpus) { smp_cpus } else { 1 };
        let tpm_state_dir = vars.path("TPM_STATE_DIR");
        let power_source = PowerSource::from_value(lookup(FAKE_ENV).and_then(|v| v.into_string().ok()).as_deref());
        let suspend_state = vars.path("SUSPEND_STATE");
        let wants_agent = vars.flag("QEMU_GUEST_AGENT");
        // A Linux VM saved before it had the port comes back without it, until its next boot.
        let portless = wants_agent && suspend_state.as_deref().is_some_and(suspend::saved_without_console);
        let console = media.platform_devices.virtio_console_present && !portless;
        let platform_cfg = VirtPlatformConfig {
            fdt: VirtFdtConfig {
                cpu_count: smp_cpus,
                ram_size: media.ram_size,
                // A saved CPU resumes at EL1, even after a settings change.
                nested_virtualization: wants_agent
                    && console
                    && vars.flag("NESTED_VIRTUALIZATION")
                    && !suspend_state.as_deref().is_some_and(Path::exists),
            },
            devices: VirtPlatformDeviceConfig {
                tpm_tis_present: tpm_state_dir.is_some(),
                virtio_console_present: console,
                host_power: crate::host_power::initial_reading(&power_source),
                ..media.platform_devices
            },
        };
        let ram_size = usize::try_from(media.ram_size).expect("guest RAM size does not fit usize");
        assert!(
            ram_size >= 128 * 1024 * 1024,
            "guest RAM must be at least 128 MiB"
        );
        println!("Guest RAM: {} MiB", media.ram_size / MIB);
        println!("SMP CPUs advertised: {smp_cpus}");
        let watchdog_ms = (!vars.flag("BOOT_PROBE_WATCHDOG_DISABLED"))
            .then(|| vars.number("BOOT_PROBE_WATCHDOG_MS").unwrap_or(WATCHDOG_MS));
        match watchdog_ms {
            Some(ms) => println!("Boot watchdog: {ms} ms per boot generation"),
            None => println!("Boot watchdog: disabled; guest/user shutdown required"),
        }
        let max_reboots = vars.number("BOOT_PROBE_MAX_REBOOTS").unwrap_or(DEFAULT_MAX_REBOOTS);
        println!("PSCI SYSTEM_RESET max reboots: {max_reboots}");
        Self {
            media,
            guest_tools: vars.path("GUEST_TOOLS"),
            disk_boots_first: vars.flag("DISK_BOOTS_FIRST"),
            nvme_unlocked_io: vars.text("NVME_UNLOCKED_IO").as_deref() != Some("0"),
            guest_resolution: vars.text("GUEST_RESOLUTION"),
            suspend_state,
            qemu_guest_agent: wants_agent && console,
            linux_share: vars.path("LINUX_SHARE"),
            smp_cpus,
            tpm_state_dir,
            tpm_key_stdin: vars.flag("TPM_KEY_STDIN"),
            platform_cfg,
            hda_coreaudio: vars.flag("HDA_COREAUDIO"),
            virtio_gpu_3d,
            gamepad: vars.flag("USB_GAMEPAD"),
            camera_app_pid: vars.number("USB_CAMERA_APP_PID").and_then(|n| i32::try_from(n).ok()).filter(|pid| *pid > 0),
            power_source,
            ram_size,
            watchdog_ms,
            reboot_plan: if vars.flag("EXIT_ON_RESET") {
                RebootPlan::Recreate
            } else {
                RebootPlan::InProcess { max_reboots }
            },
            max_exits: exit_cap(vars.number("BOOT_PROBE_MAX_EXITS")),
            stop_on_linux: vars.flag_or("BOOT_PROBE_STOP_ON_LINUX", true),
            serial_out: vars.text("BOOT_PROBE_SERIAL_OUT"),
        }
    }

    /// The suspended VM this start continues.
    pub(crate) fn suspended(&self) -> Option<&Path> {
        self.suspend_state.as_deref().filter(|path| path.exists())
    }
}

fn boot_media(vars: &Vars<'_>, virtio_gpu_3d: bool) -> VirtBootMediaConfig {
    let mut media = VirtBootMediaConfig::qemu_defaults();
    if let Some(mib) = vars.text("RAM_MIB") {
        let mib: u64 = mib.parse().expect("BRIDGEVM_RAM_MIB must be a positive integer");
        media.ram_size = mib.checked_mul(MIB).expect("BRIDGEVM_RAM_MIB overflow");
    }
    if let Some(path) = vars.path("AARCH64_UEFI_CODE") {
        media.firmware_code_path = path;
    }
    if let Some(flash_vars) = vars.disk("AARCH64_UEFI_VARS") {
        media.flash_vars = flash_vars;
    }
    media.installer_iso_path = vars.path("INSTALLER_ISO");
    media.nvme_disk = vars.disk("NVME_DISK");
    media.nvme_target = vars.disk("NVME_DISK2");
    // One path per line.
    let data_disks = vars.text("DATA_DISKS").unwrap_or_default();
    let data_disks = data_disks.lines().filter(|path| !path.is_empty());
    media.data_disks = data_disks.map(PathBuf::from).collect();
    media.rollback_dir = vars.path("ROLLBACK_DIR");

    let virtio_gpu_present = vars.flag("VIRTIO_GPU");
    media.platform_devices = VirtPlatformDeviceConfig {
        xhci_present: !vars.flag("DISABLE_XHCI"),
        hda_present: vars.flag("HDA"),
        // Expose the PCI installer slot only with an ISO in it: an empty slot is a
        // controller Windows binds viostor to and cannot start (code 10, #685).
        // Device numbers are fixed, so leaving 00:03.0 out moves nothing else.
        virtio_boot_media_present: media.installer_iso_path.is_some(),
        virtio_net_present: vars.flag("VIRTIO_NET"),
        virtio_net_backend: VirtioNetBackendKind::from_env_value(
            vars.text("VIRTIO_NET_BACKEND").as_deref(),
        ),
        virtio_gpu_present,
        // Beside the 3D device it would get the 3D driver too, without a renderer.
        second_display_present: virtio_gpu_present
            && !virtio_gpu_3d
            && vars.flag("SECOND_DISPLAY"),
        virtio_gpu_pci_device_id: match vars.text("VIRTIO_GPU_PCI_DEVICE_ID") {
            Some(id) => parse_u64(&id)
                .and_then(|id| u16::try_from(id).ok())
                .expect("BRIDGEVM_VIRTIO_GPU_PCI_DEVICE_ID must be a hex/decimal u16"),
            None if vars.flag("VIRTIO_GPU_3D_BIND_ID") => VIRTIO_GPU_3D_DRIVER_PCI_DEVICE_ID,
            None => bridgevm_hvf::pcie::VIRTIO_GPU_DEVICE_ID,
        },
        virtio_console_present: vars.flag("VIRTIO_CONSOLE"),
        ramfb_present: vars.flag("RAMFB"),
        ..VirtPlatformDeviceConfig::default()
    };
    media
}

#[cfg(test)]
#[path = "probe_config_tests.rs"]
mod tests;
