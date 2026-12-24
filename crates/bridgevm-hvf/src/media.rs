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
    io::{self},
    path::PathBuf,
};

use crate::platform_virt::VirtPlatformDeviceConfig;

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

/// Path A boot media selected for a live run.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VirtBootMediaConfig {
    pub ram_size: u64,
    pub firmware_code_path: PathBuf,
    pub flash_vars: WritableMedia,
    pub installer_iso_path: Option<PathBuf>,
    pub nvme_disk: Option<WritableMedia>,
    /// Optional blank NSID-2 target namespace (Windows install destination),
    /// backed by a host raw file so a large sparse target avoids resident RAM.
    pub nvme_target: Option<WritableMedia>,
    /// The user's raw data disks, written in place (NSID 3 on).
    pub data_disks: Vec<PathBuf>,
    /// Rollback mode: this session runs on clones of the disk and variables in
    /// this directory, which the runner removes when Windows shuts down.
    pub rollback_dir: Option<PathBuf>,
    pub platform_devices: VirtPlatformDeviceConfig,
}

impl VirtBootMediaConfig {
    pub fn qemu_defaults() -> Self {
        Self {
            ram_size: DEFAULT_RAM_MIB * MIB,
            firmware_code_path: PathBuf::from(DEFAULT_QEMU_AARCH64_CODE),
            flash_vars: WritableMedia::new(DEFAULT_QEMU_AARCH64_VARS),
            installer_iso_path: None,
            nvme_disk: None,
            nvme_target: None,
            data_disks: Vec::new(),
            rollback_dir: None,
            platform_devices: VirtPlatformDeviceConfig::default(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_path(name: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        std::env::temp_dir().join(format!(
            "bridgevm-hvf-media-{name}-{}-{nanos}",
            std::process::id()
        ))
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
        assert!(cfg.nvme_disk.is_none());
        assert_eq!(
            cfg.platform_devices,
            crate::platform_virt::VirtPlatformDeviceConfig::default()
        );
    }
}
