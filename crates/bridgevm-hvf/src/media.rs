//! Host-file media plumbing for the Path A `virt` platform.
//!
//! The live probes and the eventual engine-facing VM configuration both need the
//! same boring but important behavior: load bounded firmware/media files and
//! persist writable guest state (UEFI vars, raw disks) either to an explicit
//! snapshot path or back to the input file.

#[path = "bounded_read.rs"] // input-side size bound, the counterpart to atomic writes
mod bounded_read;
#[path = "media_lock.rs"] // exclusive writer leases for the media declared here
pub mod lock;
pub use bounded_read::{read_bounded_file, read_file_into};
#[path = "media_persist.rs"]
mod persistence;
use std::{
    env,
    io::{self},
    path::PathBuf,
};

use crate::platform_virt::{VirtPlatformDeviceConfig, VirtioNetBackendKind};

// The default firmware code volume is vendored in-repo: a pinned
// tianocore/edk2 ArmVirtQemu build with Secure Boot and TPM2 measurement.
// Homebrew's stale qemu-11.0.1
// `edk2-aarch64-code.fd` does NOT bind our NVMe endpoint (its older
// NvmExpressDxe/PciBus never reads the controller registers), whereas a
// firmware built from current edk2 binds it and boots Windows from NVMe.
// The variable store stays on the (version-insensitive) Homebrew template.
pub const DEFAULT_QEMU_AARCH64_CODE: &str = concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/firmware/edk2-aarch64-secure-code.fd"
);
/// Linked share dir: a Cellar path pins a version and had stopped resolving.
pub const DEFAULT_QEMU_AARCH64_VARS: &str = "/opt/homebrew/share/qemu/edk2-arm-vars.fd";
pub const DEFAULT_LINUX_CMDLINE: &str = "console=ttyAMA0 earlycon=pl011,0x09000000 acpi=force";
pub const DEFAULT_RAM_MIB: u64 = 512;
pub const MIB: u64 = 1024 * 1024;
pub const VIRTIO_GPU_3D_DRIVER_PCI_DEVICE_ID: u16 = 0x10f7;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MediaWriteKind {
    Snapshot,
    WriteBack,
}

impl MediaWriteKind {
    pub fn label(self, subject: &str) -> String {
        match self {
            Self::Snapshot => format!("{subject} snapshot written"),
            Self::WriteBack => format!("{subject} written back"),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MediaWrite {
    pub kind: MediaWriteKind,
    pub path: PathBuf,
    pub bytes: usize,
}

/// A writable host-file media slot with optional snapshot/writeback policy.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WritableMedia {
    pub path: PathBuf,
    pub snapshot_path: Option<PathBuf>,
    pub write_back: bool,
}

impl WritableMedia {
    pub fn new(path: impl Into<PathBuf>) -> Self {
        Self {
            path: path.into(),
            snapshot_path: None,
            write_back: false,
        }
    }

    pub fn with_snapshot_path(mut self, path: Option<impl Into<PathBuf>>) -> Self {
        self.snapshot_path = path.map(Into::into);
        self
    }

    pub fn with_write_back(mut self, write_back: bool) -> Self {
        self.write_back = write_back;
        self
    }

    pub fn read_bounded(&self, max_bytes: usize) -> io::Result<Vec<u8>> {
        read_bounded_file(&self.path, max_bytes)
    }
}

/// Direct Linux boot inputs exposed through fixed fw_cfg selectors.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LinuxBootMedia {
    pub kernel_path: PathBuf,
    pub initrd_path: Option<PathBuf>,
    pub cmdline: String,
}

impl LinuxBootMedia {
    pub fn new(kernel_path: impl Into<PathBuf>) -> Self {
        Self {
            kernel_path: kernel_path.into(),
            initrd_path: None,
            cmdline: DEFAULT_LINUX_CMDLINE.to_string(),
        }
    }

    pub fn with_initrd_path(mut self, path: Option<impl Into<PathBuf>>) -> Self {
        self.initrd_path = path.map(Into::into);
        self
    }

    pub fn with_cmdline(mut self, cmdline: impl Into<String>) -> Self {
        self.cmdline = cmdline.into();
        self
    }

    pub fn read_kernel_bounded(&self, max_bytes: usize) -> io::Result<Vec<u8>> {
        read_bounded_file(&self.kernel_path, max_bytes)
    }

    pub fn read_initrd_bounded(&self, max_bytes: usize) -> io::Result<Option<Vec<u8>>> {
        self.initrd_path
            .as_ref()
            .map(|path| read_bounded_file(path, max_bytes))
            .transpose()
    }

    /// The bundled EDK2 loader requires the command-line blob to include its
    /// terminating NUL. Environment variables cannot carry NULs, so append one.
    pub fn cmdline_bytes(&self) -> Vec<u8> {
        let mut bytes = self.cmdline.as_bytes().to_vec();
        bytes.push(0);
        bytes
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InstallerIsoTransport {
    Pci,
    Mmio,
}

impl InstallerIsoTransport {
    pub fn from_env_value(value: Option<&str>) -> Self {
        let Some(value) = value else {
            return Self::Pci;
        };
        let value = value.trim();
        if value.eq_ignore_ascii_case("pci") {
            Self::Pci
        } else if value.eq_ignore_ascii_case("mmio") {
            Self::Mmio
        } else {
            panic!("BRIDGEVM_INSTALLER_ISO_TRANSPORT must be 'pci' or 'mmio'");
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::Pci => "pci",
            Self::Mmio => "mmio",
        }
    }
}

/// Path A boot media selected for a live run.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VirtBootMediaConfig {
    pub ram_size: u64,
    pub firmware_code_path: PathBuf,
    pub flash_vars: WritableMedia,
    pub installer_iso_path: Option<PathBuf>,
    pub installer_iso_transport: InstallerIsoTransport,
    pub nvme_disk: Option<WritableMedia>,
    /// Optional blank NSID-2 target namespace (Windows install destination),
    /// backed by a host raw file so a large sparse target avoids resident RAM.
    pub nvme_target: Option<WritableMedia>,
    /// The user's raw data disks, written in place (NSID 3 on).
    pub data_disks: Vec<PathBuf>,
    /// Rollback mode: this session runs on clones of the disk and variables in
    /// this directory, which the runner removes when Windows shuts down.
    pub rollback_dir: Option<PathBuf>,
    pub linux_boot: Option<LinuxBootMedia>,
    pub platform_devices: VirtPlatformDeviceConfig,
}

impl VirtBootMediaConfig {
    pub fn qemu_defaults() -> Self {
        Self {
            ram_size: DEFAULT_RAM_MIB * MIB,
            firmware_code_path: PathBuf::from(DEFAULT_QEMU_AARCH64_CODE),
            flash_vars: WritableMedia::new(DEFAULT_QEMU_AARCH64_VARS),
            installer_iso_path: None,
            installer_iso_transport: InstallerIsoTransport::Pci,
            nvme_disk: None,
            nvme_target: None,
            data_disks: Vec::new(),
            rollback_dir: None,
            linux_boot: None,
            platform_devices: VirtPlatformDeviceConfig::default(),
        }
    }

    pub fn from_probe_env() -> Self {
        let mut cfg = Self::qemu_defaults();
        if let Ok(mib) = env::var("BRIDGEVM_RAM_MIB") {
            let mib = mib
                .parse::<u64>()
                .expect("BRIDGEVM_RAM_MIB must be a positive integer");
            assert!(mib > 0, "BRIDGEVM_RAM_MIB must be non-zero");
            cfg.ram_size = mib.checked_mul(MIB).expect("BRIDGEVM_RAM_MIB overflow");
        }
        if let Ok(path) = env::var("BRIDGEVM_AARCH64_UEFI_CODE") {
            cfg.firmware_code_path = PathBuf::from(path);
        }
        if let Ok(path) = env::var("BRIDGEVM_AARCH64_UEFI_VARS") {
            cfg.flash_vars.path = PathBuf::from(path);
        }
        cfg.flash_vars.snapshot_path = env::var("BRIDGEVM_AARCH64_UEFI_VARS_OUT")
            .ok()
            .map(PathBuf::from);
        cfg.flash_vars.write_back = env_flag("BRIDGEVM_AARCH64_UEFI_VARS_WRITABLE");

        cfg.installer_iso_path = env::var("BRIDGEVM_INSTALLER_ISO").ok().map(PathBuf::from);
        cfg.installer_iso_transport = InstallerIsoTransport::from_env_value(
            env::var("BRIDGEVM_INSTALLER_ISO_TRANSPORT").ok().as_deref(),
        );

        cfg.nvme_disk = env::var("BRIDGEVM_NVME_DISK").ok().map(|path| {
            WritableMedia::new(path)
                .with_snapshot_path(env::var("BRIDGEVM_NVME_DISK_OUT").ok())
                .with_write_back(env_flag("BRIDGEVM_NVME_DISK_WRITABLE"))
        });

        cfg.nvme_target = env::var("BRIDGEVM_NVME_DISK2").ok().map(|path| {
            WritableMedia::new(path)
                .with_snapshot_path(env::var("BRIDGEVM_NVME_DISK2_OUT").ok())
                .with_write_back(env_flag("BRIDGEVM_NVME_DISK2_WRITABLE"))
        });

        // One path per line.
        cfg.data_disks = env::var("BRIDGEVM_DATA_DISKS")
            .unwrap_or_default()
            .lines()
            .filter(|path| !path.is_empty())
            .map(PathBuf::from)
            .collect();

        cfg.rollback_dir = env::var_os("BRIDGEVM_ROLLBACK_DIR")
            .filter(|path| !path.is_empty())
            .map(PathBuf::from);

        cfg.linux_boot = env::var("BRIDGEVM_LINUX_KERNEL").ok().map(|path| {
            let cmdline =
                env::var("BRIDGEVM_LINUX_CMDLINE").unwrap_or_else(|_| DEFAULT_LINUX_CMDLINE.into());
            LinuxBootMedia::new(path)
                .with_initrd_path(env::var("BRIDGEVM_LINUX_INITRD").ok())
                .with_cmdline(cmdline)
        });

        cfg.platform_devices.xhci_present = !env_flag("BRIDGEVM_DISABLE_XHCI");
        cfg.platform_devices.hda_present = env_flag("BRIDGEVM_HDA");
        let virtio_iso_present = !env_flag("BRIDGEVM_DISABLE_VIRTIO_ISO");
        // Expose the PCI installer slot only with an ISO in it: an empty slot is a
        // controller Windows binds viostor to and cannot start (code 10, #685).
        // Device numbers are fixed, so leaving 00:03.0 out moves nothing else.
        cfg.platform_devices.virtio_boot_media_present = virtio_iso_present
            && cfg.installer_iso_path.is_some()
            && cfg.installer_iso_transport == InstallerIsoTransport::Pci;
        cfg.platform_devices.disk_boots_first = env_flag("BRIDGEVM_DISK_BOOTS_FIRST");
        cfg.platform_devices.virtio_net_present = env_flag("BRIDGEVM_VIRTIO_NET");
        cfg.platform_devices.virtio_gpu_present = env_flag("BRIDGEVM_VIRTIO_GPU");
        // Beside the 3D device it would get the 3D driver too, without a renderer.
        cfg.platform_devices.second_display_present = cfg.platform_devices.virtio_gpu_present
            && !env_flag("BRIDGEVM_VIRTIO_GPU_3D")
            && env_flag("BRIDGEVM_SECOND_DISPLAY");
        // The BOOT_TIMER desktop probe communicates exclusively over the
        // virtio-console agent port. Make the probe self-contained even for
        // direct probe invocations that do not use the installed-boot wrapper.
        cfg.platform_devices.virtio_console_present =
            env_flag("BRIDGEVM_VIRTIO_CONSOLE") || env_flag("BRIDGEVM_BOOT_TIMER_DESKTOP_AGENT");
        cfg.platform_devices.virtio_gpu_pci_device_id = virtio_gpu_pci_device_id_from_env();
        cfg.platform_devices.virtio_net_backend = VirtioNetBackendKind::from_env_value(
            env::var("BRIDGEVM_VIRTIO_NET_BACKEND").ok().as_deref(),
        );
        cfg.platform_devices.legacy_virtio_mmio_present = virtio_iso_present;
        cfg.platform_devices.ramfb_present =
            env_flag("BRIDGEVM_RAMFB") && !env_flag("BRIDGEVM_DISABLE_RAMFB_DEVICE");
        cfg
    }
}

fn env_flag(name: &str) -> bool {
    let Ok(value) = env::var(name) else {
        return false;
    };
    let value = value.trim();
    value == "1"
        || value.eq_ignore_ascii_case("true")
        || value.eq_ignore_ascii_case("yes")
        || value.eq_ignore_ascii_case("on")
}

fn parse_optional_u16_env(name: &str) -> Option<u16> {
    let value = env::var(name).ok()?;
    let trimmed = value.trim();
    let digits = trimmed
        .strip_prefix("0x")
        .or_else(|| trimmed.strip_prefix("0X"));
    let parsed = match digits {
        Some(hex) => u16::from_str_radix(hex, 16),
        None => trimmed.parse(),
    };
    Some(parsed.unwrap_or_else(|_| panic!("{name} must be a hex/decimal u16")))
}

fn virtio_gpu_pci_device_id_from_env() -> u16 {
    parse_optional_u16_env("BRIDGEVM_VIRTIO_GPU_PCI_DEVICE_ID").unwrap_or_else(|| {
        if env_flag("BRIDGEVM_VIRTIO_GPU_3D_BIND_ID") {
            VIRTIO_GPU_3D_DRIVER_PCI_DEVICE_ID
        } else {
            crate::pcie::VIRTIO_GPU_DEVICE_ID
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::sync::Mutex;
    use std::time::{SystemTime, UNIX_EPOCH};

    static ENV_LOCK: Mutex<()> = Mutex::new(());

    fn temp_path(name: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        env::temp_dir().join(format!(
            "bridgevm-hvf-media-{name}-{}-{nanos}",
            std::process::id()
        ))
    }

    fn clear_probe_disable_env() {
        for name in [
            "BRIDGEVM_DISABLE_XHCI",
            "BRIDGEVM_HDA",
            "BRIDGEVM_DISABLE_VIRTIO_ISO",
            "BRIDGEVM_VIRTIO_NET",
            "BRIDGEVM_VIRTIO_GPU",
            "BRIDGEVM_VIRTIO_CONSOLE",
            "BRIDGEVM_BOOT_TIMER_DESKTOP_AGENT",
            "BRIDGEVM_VIRTIO_GPU_PCI_DEVICE_ID",
            "BRIDGEVM_VIRTIO_GPU_3D_BIND_ID",
            "BRIDGEVM_VIRTIO_NET_BACKEND",
            "BRIDGEVM_RAMFB",
            "BRIDGEVM_DISABLE_RAMFB_DEVICE",
            "BRIDGEVM_INSTALLER_ISO",
            "BRIDGEVM_INSTALLER_ISO_TRANSPORT",
        ] {
            env::remove_var(name);
        }
    }

    #[test]
    fn bounded_read_rejects_oversized_file() {
        let path = temp_path("oversized");
        let file = fs::File::create(&path).unwrap();
        file.set_len(512 * 1024 * 1024).unwrap();
        let err = read_bounded_file(&path, 3).unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::InvalidData);
        assert!(err.to_string().contains("536870912 bytes"));
        fs::remove_file(path).ok();
    }

    #[test]
    fn a_file_read_into_a_region_fills_its_start_and_must_fit() {
        let path = temp_path("into-region");
        fs::write(&path, b"vars").unwrap();
        let mut region = [0xff; 6];
        assert_eq!(read_file_into(&path, &mut region).unwrap(), 4);
        assert_eq!(&region, b"vars\xff\xff", "the rest stays erased");
        let err = read_file_into(&path, &mut [0; 3]).unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::InvalidData);
        fs::remove_file(path).ok();
    }

    #[test]
    fn writable_media_persists_snapshot_and_writeback() {
        let source = temp_path("source");
        let snapshot = temp_path("snapshot");
        fs::write(&source, [0xaa, 0xbb]).unwrap();

        let media = WritableMedia::new(&source)
            .with_snapshot_path(Some(&snapshot))
            .with_write_back(true);
        let writes = media.persist(&[0x11, 0x22, 0x33]).unwrap();
        assert_eq!(writes.len(), 2);
        assert_eq!(writes[0].kind, MediaWriteKind::Snapshot);
        assert_eq!(writes[0].path, snapshot);
        assert_eq!(writes[0].bytes, 3);
        assert_eq!(writes[1].kind, MediaWriteKind::WriteBack);
        assert_eq!(writes[1].path, source);
        assert_eq!(fs::read(&writes[0].path).unwrap(), [0x11, 0x22, 0x33]);
        assert_eq!(fs::read(&writes[1].path).unwrap(), [0x11, 0x22, 0x33]);

        fs::remove_file(&writes[0].path).ok();
        fs::remove_file(&writes[1].path).ok();
    }

    #[test]
    fn vendored_firmware_code_volume_exists() {
        // The default firmware code volume must ship in-repo so NVMe boot works
        // out of the box (the Homebrew firmware cannot bind our NVMe endpoint).
        let fw = PathBuf::from(DEFAULT_QEMU_AARCH64_CODE);
        let bytes = fs::read(&fw)
            .unwrap_or_else(|e| panic!("vendored firmware {} missing: {e}", fw.display()));
        // Sanity-check it is a real tianocore firmware volume by finding the
        // "_FVH" firmware-volume-header signature (ArmVirtQemu carries it a
        // little way into the image, not at a fixed offset).
        assert!(bytes.len() > 0x2000, "firmware volume truncated");
        assert!(
            bytes[..0x4000].windows(4).any(|w| w == b"_FVH"),
            "not an EDK2 firmware volume"
        );
        assert_eq!(bytes.len(), 3 * 1024 * 1024, "unexpected firmware size");
    }

    #[test]
    fn qemu_defaults_are_the_stock_armvirtqemu_paths() {
        let cfg = VirtBootMediaConfig::qemu_defaults();
        assert_eq!(
            cfg.firmware_code_path,
            PathBuf::from(DEFAULT_QEMU_AARCH64_CODE)
        );
        assert_eq!(
            cfg.flash_vars.path,
            PathBuf::from(DEFAULT_QEMU_AARCH64_VARS)
        );
        assert_eq!(cfg.ram_size, DEFAULT_RAM_MIB * MIB);
        assert!(cfg.installer_iso_path.is_none());
        assert_eq!(cfg.installer_iso_transport, InstallerIsoTransport::Pci);
        assert!(cfg.nvme_disk.is_none());
        assert!(cfg.linux_boot.is_none());
        assert_eq!(
            cfg.platform_devices,
            crate::platform_virt::VirtPlatformDeviceConfig::default()
        );
    }

    #[test]
    fn probe_disable_env_parses_device_omission_switches() {
        let _guard = ENV_LOCK.lock().unwrap();
        clear_probe_disable_env();
        env::set_var("BRIDGEVM_DISABLE_XHCI", "true");
        env::set_var("BRIDGEVM_DISABLE_VIRTIO_ISO", "yes");
        env::set_var("BRIDGEVM_RAMFB", "1");
        env::set_var("BRIDGEVM_DISABLE_RAMFB_DEVICE", "on");

        let cfg = VirtBootMediaConfig::from_probe_env();

        assert!(!cfg.platform_devices.xhci_present);
        assert!(!cfg.platform_devices.hda_present);
        assert!(!cfg.platform_devices.virtio_boot_media_present);
        assert!(!cfg.platform_devices.virtio_net_present);
        assert!(!cfg.platform_devices.legacy_virtio_mmio_present);
        assert!(!cfg.platform_devices.ramfb_present);
        clear_probe_disable_env();
    }

    #[test]
    fn probe_disable_env_keeps_devices_for_falsey_values() {
        let _guard = ENV_LOCK.lock().unwrap();
        clear_probe_disable_env();
        env::set_var("BRIDGEVM_DISABLE_XHCI", "0");
        env::set_var("BRIDGEVM_DISABLE_VIRTIO_ISO", "false");
        env::set_var("BRIDGEVM_INSTALLER_ISO", "/installer.iso");
        env::set_var("BRIDGEVM_RAMFB", "1");
        env::set_var("BRIDGEVM_DISABLE_RAMFB_DEVICE", "no");
        env::set_var("BRIDGEVM_BOOT_TIMER_DESKTOP_AGENT", "false");

        let cfg = VirtBootMediaConfig::from_probe_env();

        assert!(cfg.platform_devices.xhci_present);
        assert!(cfg.platform_devices.virtio_boot_media_present);
        assert!(!cfg.platform_devices.virtio_net_present);
        assert!(!cfg.platform_devices.virtio_console_present);
        assert!(cfg.platform_devices.legacy_virtio_mmio_present);
        assert!(cfg.platform_devices.ramfb_present);
        clear_probe_disable_env();
    }

    #[test]
    fn probe_env_omits_the_pci_installer_slot_without_an_iso() {
        let _guard = ENV_LOCK.lock().unwrap();
        clear_probe_disable_env();

        let cfg = VirtBootMediaConfig::from_probe_env();
        assert!(!cfg.platform_devices.virtio_boot_media_present);
        assert!(cfg.platform_devices.legacy_virtio_mmio_present);

        env::set_var("BRIDGEVM_INSTALLER_ISO", "/installer.iso");
        env::set_var("BRIDGEVM_INSTALLER_ISO_TRANSPORT", "mmio");
        let cfg = VirtBootMediaConfig::from_probe_env();
        assert!(!cfg.platform_devices.virtio_boot_media_present);
        assert!(cfg.platform_devices.legacy_virtio_mmio_present);

        env::remove_var("BRIDGEVM_INSTALLER_ISO_TRANSPORT");
        let cfg = VirtBootMediaConfig::from_probe_env();
        assert!(cfg.platform_devices.virtio_boot_media_present);
        clear_probe_disable_env();
    }

    #[test]
    fn probe_env_enables_virtio_net_when_truthy() {
        let _guard = ENV_LOCK.lock().unwrap();
        clear_probe_disable_env();
        env::set_var("BRIDGEVM_VIRTIO_NET", "yes");

        let cfg = VirtBootMediaConfig::from_probe_env();

        assert!(cfg.platform_devices.virtio_net_present);
        clear_probe_disable_env();
    }

    #[test]
    fn probe_env_enables_hda_when_truthy() {
        let _guard = ENV_LOCK.lock().unwrap();
        clear_probe_disable_env();
        env::set_var("BRIDGEVM_HDA", "yes");

        let cfg = VirtBootMediaConfig::from_probe_env();

        assert!(cfg.platform_devices.hda_present);
        clear_probe_disable_env();
    }

    #[test]
    fn probe_env_enables_virtio_gpu_when_truthy() {
        let _guard = ENV_LOCK.lock().unwrap();
        clear_probe_disable_env();
        env::set_var("BRIDGEVM_VIRTIO_GPU", "yes");

        let cfg = VirtBootMediaConfig::from_probe_env();

        assert!(cfg.platform_devices.virtio_gpu_present);
        clear_probe_disable_env();
    }

    #[test]
    fn probe_env_enables_virtio_console_when_truthy() {
        let _guard = ENV_LOCK.lock().unwrap();
        clear_probe_disable_env();
        env::set_var("BRIDGEVM_VIRTIO_CONSOLE", "yes");

        let cfg = VirtBootMediaConfig::from_probe_env();

        assert!(cfg.platform_devices.virtio_console_present);
        clear_probe_disable_env();
    }

    #[test]
    fn boot_timer_agent_signal_implies_virtio_console() {
        let _guard = ENV_LOCK.lock().unwrap();
        clear_probe_disable_env();
        env::set_var("BRIDGEVM_BOOT_TIMER_DESKTOP_AGENT", "yes");

        let cfg = VirtBootMediaConfig::from_probe_env();

        assert!(cfg.platform_devices.virtio_console_present);
        clear_probe_disable_env();
    }

    #[test]
    fn probe_env_parses_virtio_gpu_pci_device_id_override() {
        let _guard = ENV_LOCK.lock().unwrap();
        clear_probe_disable_env();
        env::set_var("BRIDGEVM_VIRTIO_GPU_PCI_DEVICE_ID", "0x10F7");

        let cfg = VirtBootMediaConfig::from_probe_env();

        assert_eq!(cfg.platform_devices.virtio_gpu_pci_device_id, 0x10f7);
        clear_probe_disable_env();
    }

    #[test]
    fn probe_env_uses_3d_bind_id_alias_for_viogpu3d() {
        let _guard = ENV_LOCK.lock().unwrap();
        clear_probe_disable_env();
        env::set_var("BRIDGEVM_VIRTIO_GPU_3D_BIND_ID", "1");

        let cfg = VirtBootMediaConfig::from_probe_env();

        assert_eq!(
            cfg.platform_devices.virtio_gpu_pci_device_id,
            VIRTIO_GPU_3D_DRIVER_PCI_DEVICE_ID
        );
        clear_probe_disable_env();
    }

    #[test]
    fn explicit_virtio_gpu_pci_device_id_override_wins_over_3d_bind_alias() {
        let _guard = ENV_LOCK.lock().unwrap();
        clear_probe_disable_env();
        env::set_var("BRIDGEVM_VIRTIO_GPU_3D_BIND_ID", "1");
        env::set_var("BRIDGEVM_VIRTIO_GPU_PCI_DEVICE_ID", "0x1050");

        let cfg = VirtBootMediaConfig::from_probe_env();

        assert_eq!(
            cfg.platform_devices.virtio_gpu_pci_device_id,
            crate::pcie::VIRTIO_GPU_DEVICE_ID
        );
        clear_probe_disable_env();
    }

    #[test]
    fn installer_iso_transport_defaults_to_pci_and_allows_mmio_fallback() {
        // Given no explicit installer ISO transport selector.
        let default_transport = InstallerIsoTransport::from_env_value(None);

        // Then PCI boot media is selected by default.
        assert_eq!(default_transport, InstallerIsoTransport::Pci);

        // Given the legacy virtio-mmio fallback selector.
        let fallback_transport = InstallerIsoTransport::from_env_value(Some("mmio"));

        // Then legacy virtio-mmio is selected explicitly.
        assert_eq!(fallback_transport, InstallerIsoTransport::Mmio);
    }

    #[test]
    fn linux_cmdline_bytes_are_nul_terminated() {
        let media = LinuxBootMedia::new("/tmp/Image").with_cmdline("console=ttyAMA0");
        assert_eq!(media.cmdline_bytes(), b"console=ttyAMA0\0");
    }

    #[test]
    fn linux_boot_media_reads_optional_initrd() {
        let kernel = temp_path("kernel");
        let initrd = temp_path("initrd");
        fs::write(&kernel, [0x4d, 0x5a]).unwrap();
        fs::write(&initrd, [1, 2, 3]).unwrap();

        let media = LinuxBootMedia::new(&kernel).with_initrd_path(Some(&initrd));
        assert_eq!(media.read_kernel_bounded(4).unwrap(), [0x4d, 0x5a]);
        assert_eq!(media.read_initrd_bounded(4).unwrap().unwrap(), [1, 2, 3]);

        fs::remove_file(kernel).ok();
        fs::remove_file(initrd).ok();
    }
}
