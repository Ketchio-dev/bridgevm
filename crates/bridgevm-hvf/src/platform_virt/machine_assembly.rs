//! The VirtPlatform struct, its construction and reset: fw_cfg control files, ACPI/SMBIOS/DTB, PCIe and device instantiation.

use super::teardown_records::TeardownRecords;
use super::*;
use crate::acpi::build_acpi_with_devices;
use crate::acpi::AcpiDeviceConfig;
use crate::acpi::ACPI_LOADER_FILE;
use crate::acpi::ACPI_RSDP_FILE;
use crate::acpi::ACPI_TABLE_FILE;
use crate::acpi::ACPI_TPM_LOG_FILE;
use crate::acpi_ged::AcpiGed;
use crate::dtb::build_virt_fdt_with_devices;
use crate::dtb::VirtFdtConfig;
use crate::dtb::VirtFdtDeviceConfig;
use crate::fwcfg::FwCfg;
use crate::fwcfg::GuestMemoryMut;
use crate::hda::HdaController;
use crate::host_power::HostPowerPage;
use crate::machine;
use crate::msix::MsixMessage;
use crate::nvme::NvmeCompletionEvent;
use crate::nvme::NvmeController;
use crate::pcie::PcieEcam;
use crate::pcie::PcieEcamConfig;
use crate::pflash::P30NorFlash;
use crate::pl011::Pl011;
use crate::pl031::Pl031;
use crate::ramfb::Ramfb;
use crate::ramfb::RAMFB_CONFIG_SIZE;
use crate::ramfb::RAMFB_FW_CFG_FILE;
use crate::smbios::build_smbios;
use crate::smbios::SMBIOS_ANCHOR_FILE;
use crate::smbios::SMBIOS_TABLE_FILE;
use crate::tpm_ppi::build_fw_cfg_tpm_config;
use crate::tpm_ppi::TpmPpi;
use crate::tpm_ppi::TPM_PPI_FW_CFG_FILE;
use crate::tpm_tis::Tpm2Backend;
use crate::tpm_tis::TpmBackendError;
use crate::tpm_tis::TpmTis;
use crate::virtio_blk::VirtioPciBlock;
use crate::virtio_console::VirtioPciConsole;
use crate::virtio_fs::{VirtioPciFs, MOUNT_BY_SYSTEMD};
use crate::virtio_gpu::VirtioPciGpu;
use crate::virtio_net::VirtioPciNet;
use crate::wake_gpio::WakeGpio;
use crate::xhci::XhciController;
use std::path::PathBuf;
use std::time::Duration;
use std::time::Instant;

pub(crate) const DEFAULT_NVME_DISK_BYTES: usize = 16 * 1024 * 1024;

/// The boot media's firmware path: virtio-blk is PCI device 3.
pub(crate) const VIRTIO_BLK_PCI_BOOTORDER: &[u8] = b"/pci@i0cf8/scsi@3/disk@0,0\n\0";

/// The NVMe controller (00:01.0) before the boot media. The firmware connects
/// only the devices listed here, and takes a path without a namespace as a
/// prefix for the whole controller.
pub(crate) const DISK_FIRST_BOOTORDER: &[u8] =
    b"/pci@i0cf8/pci8086,5845@1\n/pci@i0cf8/scsi@3/disk@0,0\n\0";

/// The assembled Path A platform.
#[derive(Debug)]
pub struct VirtPlatform {
    pub(crate) devices: VirtPlatformDeviceConfig,
    pub(crate) fw_cfg: FwCfg,
    pub(crate) uart: Pl011,
    pub(crate) rtc: Pl031,
    pub(crate) pcie: PcieEcam,
    pub(crate) nvme: NvmeController,
    pub(crate) xhci: XhciController,
    pub(crate) hda: Option<HdaController>,
    pub(crate) pci_boot_media: Option<VirtioPciBlock>,
    pub(crate) virtio_net: Option<VirtioPciNet<PlatformNetBackend>>,
    pub(crate) virtio_gpu: Option<VirtioPciGpu>,
    pub(crate) second_display: Option<VirtioPciGpu>,
    pub(crate) virtio_console: Option<VirtioPciConsole>,
    pub(crate) virtio_fs: Option<VirtioPciFs>,
    pub(crate) tpm_tis: Option<TpmTis>,
    pub(crate) tpm_ppi: Option<TpmPpi>,
    pub(crate) ramfb: Ramfb,
    pub(crate) flash_vars: P30NorFlash,
    pub(crate) acpi_ged: AcpiGed,
    pub(crate) wake_gpio: Option<WakeGpio>,
    /// The Mac's power source; kept across guest resets (it is host state).
    pub(crate) host_power: Option<HostPowerPage>,
    pub(crate) pending_msix: Vec<MsixMessage>,
    pub(crate) pending_spi_levels: Vec<(u32, bool)>,
    pub(crate) nvme_completion_scratch: Vec<NvmeCompletionEvent>,
    pub(crate) dtb: Vec<u8>,
    // Minimum host-time spacing between consecutive HID interrupt-IN report
    // emissions. Windows drops keystrokes when many reports land microseconds
    // apart (the guest coalesces the interrupt-IN completions), so live runs
    // throttle emission; `Duration::ZERO` means no pacing (the default, so unit
    // tests drain a queued sequence in one call). The clock read stays in the
    // probe: it pushes `Instant::now()` in via `set_host_now`, and while
    // `host_now` is `None` (the unit-test default) the drain paths are unpaced.
    pub(crate) xhci_report_interval: Duration,
    /// Between two reports of typed text; see `set_xhci_text_report_interval`.
    pub(crate) xhci_text_report_interval: Duration,
    /// Pointer (DCI5) pacing. Follows `xhci_report_interval` unless set on its
    /// own: a 30 ms gap that protects keystrokes held the cursor at about 33 Hz.
    pub(crate) xhci_pointer_report_interval: Duration,
    pub(crate) host_now: Option<Instant>,
    pub(crate) xhci_dci3_last_emission: Option<Instant>,
    pub(crate) xhci_dci3_last_was_text: bool,
    pub(crate) xhci_dci5_last_emission: Option<Instant>,
    pub(crate) teardown_records: TeardownRecords,
}

impl VirtPlatform {
    /// Build the platform: generate the device tree from the machine map and
    /// stand up `fw_cfg` with its standard control entries and generated ACPI
    /// table-loader blobs.
    pub fn new(cfg: VirtFdtConfig) -> Self {
        Self::new_with_config(VirtPlatformConfig::new(cfg))
    }

    pub fn new_with_config(config: VirtPlatformConfig) -> Self {
        Self::new_with_config_and_tpm_backend(config, None)
    }

    /// Build a platform with an optional TPM command backend. Presence is
    /// explicit in `config.devices.tpm_tis_present`; requiring it to match the
    /// backend prevents ACPI from advertising a device that cannot execute.
    pub fn new_with_config_and_tpm_backend(
        config: VirtPlatformConfig,
        tpm_backend: Option<Box<dyn Tpm2Backend>>,
    ) -> Self {
        assert_eq!(
            config.devices.tpm_tis_present,
            tpm_backend.is_some(),
            "TPM ACPI/MMIO presence must match a concrete TPM backend"
        );
        let dtb = build_virt_fdt_with_devices(
            &config.fdt,
            VirtFdtDeviceConfig {
                legacy_virtio_mmio_present: config.devices.legacy_virtio_mmio_present,
                tpm_tis_present: config.devices.tpm_tis_present,
            },
        );
        let mut fw_cfg = FwCfg::new();
        // Minimal real control entries the firmware/OS consult.
        if config.devices.virtio_boot_media_present {
            fw_cfg.add_file("bootorder", VIRTIO_BLK_PCI_BOOTORDER.to_vec());
        }
        // `etc/system-states` advertises which ACPI S-states are enabled; the
        // firmware may write it back, so it is writable. 6 bytes: S3, S4, ... .
        fw_cfg.add_writable_file("etc/system-states", vec![0u8; 6]);
        if config.devices.ramfb_present {
            fw_cfg.add_writable_file(RAMFB_FW_CFG_FILE, vec![0u8; RAMFB_CONFIG_SIZE]);
        }
        let acpi = build_acpi_with_devices(
            config.fdt.cpu_count,
            AcpiDeviceConfig {
                tpm_tis_present: config.devices.tpm_tis_present,
                host_power_present: config.devices.host_power.is_some(),
                wake_button_present: false,
                nested_virtualization: config.fdt.nested_virtualization,
            },
        );
        fw_cfg.add_file(ACPI_RSDP_FILE, acpi.rsdp);
        fw_cfg.add_file(ACPI_TABLE_FILE, acpi.tables);
        fw_cfg.add_file(ACPI_LOADER_FILE, acpi.loader);
        if let Some(tpm_log) = acpi.tpm_log {
            fw_cfg.add_file(ACPI_TPM_LOG_FILE, tpm_log);
            // The pinned EDK2 firmware uses this compatibility record to
            // discover and initialize the PPI page before processing
            // pending OS requests. Keep it under the same TPM-presence branch
            // as ACPI, the event log, MMIO routing, and the concrete backend.
            let ppi_address = u32::try_from(machine::TPM_PPI.base)
                .expect("TPM PPI address must fit the 32-bit fw_cfg record");
            fw_cfg.add_file(
                TPM_PPI_FW_CFG_FILE,
                build_fw_cfg_tpm_config(ppi_address).to_vec(),
            );
        }
        // No firmware countdown before the boot option: ArmVirtQemu waits
        // its platform default (the 5 s "Start boot option" bar) unless the
        // boot menu is on with `etc/boot-menu-wait`, QEMU's
        // `-boot menu=on,splash-time=N`.
        fw_cfg.add_item(crate::fwcfg::KEY_BOOT_MENU, 1u16.to_le_bytes().to_vec());
        fw_cfg.add_file(
            crate::fwcfg::BOOT_MENU_WAIT_FILE,
            0u16.to_le_bytes().to_vec(),
        );
        let smbios = build_smbios(config.fdt.cpu_count, config.fdt.ram_size, None);
        fw_cfg.add_file(SMBIOS_ANCHOR_FILE, smbios.anchor);
        fw_cfg.add_file(SMBIOS_TABLE_FILE, smbios.tables);
        let mut nvme = NvmeController::new(DEFAULT_NVME_DISK_BYTES);
        nvme.set_direct_dma_enabled(!env_flag("BRIDGEVM_NVME_BUFFERED_IO"));
        let virtio_gpu = config.devices.virtio_gpu_present.then(make_virtio_gpu);
        Self {
            devices: config.devices,
            fw_cfg,
            uart: Pl011::new(),
            rtc: Pl031::new(),
            pcie: PcieEcam::new_with_config(pcie_config(&config.devices, virtio_gpu.as_ref())),
            nvme,
            xhci: XhciController::new(),
            hda: config.devices.hda_present.then(HdaController::new),
            pci_boot_media: None,
            virtio_net: config.devices.virtio_net_present.then(|| {
                VirtioPciNet::new(PlatformNetBackend::new(config.devices.virtio_net_backend))
            }),
            virtio_gpu,
            second_display: config
                .devices
                .second_display_present
                .then(make_second_display),
            virtio_console: config
                .devices
                .virtio_console_present
                .then(VirtioPciConsole::new),
            virtio_fs: None,
            tpm_tis: tpm_backend.map(TpmTis::new),
            tpm_ppi: config.devices.tpm_tis_present.then(TpmPpi::new),
            ramfb: Ramfb::new(),
            flash_vars: P30NorFlash::new(
                machine::FLASH_VARS.base,
                machine::FLASH_VARS.size as usize,
                0x40000,
            ),
            acpi_ged: AcpiGed::new(),
            wake_gpio: None,
            host_power: config.devices.host_power.map(HostPowerPage::new),
            pending_msix: Vec::new(),
            pending_spi_levels: Vec::new(),
            nvme_completion_scratch: Vec::new(),
            dtb,
            xhci_report_interval: Duration::ZERO,
            xhci_text_report_interval: Duration::ZERO,
            xhci_pointer_report_interval: Duration::ZERO,
            host_now: None,
            xhci_dci3_last_emission: None,
            xhci_dci3_last_was_text: false,
            xhci_dci5_last_emission: None,
            teardown_records: TeardownRecords::default(),
        }
    }

    /// Share a Mac folder with a Linux VM of this size, before it boots. Like
    /// the wake button, not part of the device config.
    pub fn add_shared_folder(&mut self, folder: PathBuf, cpus: u64, ram_size: u64) {
        self.pcie.add_virtio_fs();
        self.virtio_fs = Some(VirtioPciFs::new(folder));
        let smbios = build_smbios(cpus, ram_size, Some(MOUNT_BY_SYSTEMD));
        self.fw_cfg.add_file(SMBIOS_ANCHOR_FILE, smbios.anchor);
        self.fw_cfg.add_file(SMBIOS_TABLE_FILE, smbios.tables);
    }

    pub fn poll_shared_folder(&mut self, mem: &mut dyn GuestMemoryMut) {
        if self.virtio_fs.as_mut().is_some_and(|dev| dev.poll(mem)) {
            self.flush_virtio_fs_pending_msix();
        }
    }

    /// Before a suspend.
    pub fn finish_shared_folder(&mut self, mem: &mut dyn GuestMemoryMut) -> std::io::Result<()> {
        let finished = match self.virtio_fs.as_mut() {
            Some(dev) => dev.finish_requests(mem),
            None => Ok(()),
        };
        // Also after a failure: the VM runs on with the answers it got.
        self.flush_virtio_fs_pending_msix();
        finished
    }

    /// Give a Linux VM its wake button ([`crate::wake_gpio`]), before it boots.
    /// Not part of the device config: resume compares that with the suspended
    /// VM's, and would refuse every VM saved without this.
    pub fn add_wake_button(&mut self, cpu_count: u64, nested_virtualization: bool) {
        self.wake_gpio = Some(WakeGpio::default());
        let acpi = build_acpi_with_devices(
            cpu_count,
            AcpiDeviceConfig {
                tpm_tis_present: self.devices.tpm_tis_present,
                host_power_present: self.devices.host_power.is_some(),
                wake_button_present: true,
                nested_virtualization,
            },
        );
        self.fw_cfg.add_file(ACPI_RSDP_FILE, acpi.rsdp);
        self.fw_cfg.add_file(ACPI_TABLE_FILE, acpi.tables);
        self.fw_cfg.add_file(ACPI_LOADER_FILE, acpi.loader);
    }

    /// Feed the current host time to the platform once per run-loop iteration.
    /// The report-pacing gate and HDA DMA read this. The probe passes
    /// `Instant::now()`; the platform keeps the VM's time (vm_clock), which
    /// leaves out paused time, so pacing continues where a pause began. Unit
    /// tests that never call this keep pacing inert.
    pub fn set_host_now(&mut self, now: Instant) {
        self.host_now = Some(crate::vm_clock::active_at(now));
    }

    /// Reset for the next boot. A TPM backend reset failure returns before any
    /// device is touched; the caller must stop the run instead of booting.
    pub fn reset(&mut self) -> Result<(), TpmBackendError> {
        self.tpm_tis.as_mut().map_or(Ok(()), TpmTis::reset)?;
        let pci_boot_media_irq_was_high = self
            .pci_boot_media
            .as_ref()
            .is_some_and(VirtioPciBlock::interrupt_line_level);
        self.fw_cfg.reset_runtime_state();
        if self.devices.ramfb_present {
            self.fw_cfg.reset_file_bytes(RAMFB_FW_CFG_FILE, 0);
        }
        self.uart = Pl011::new();
        self.rtc = Pl031::new();
        self.pcie = PcieEcam::new_with_config(pcie_config(&self.devices, self.virtio_gpu.as_ref()));
        if self.virtio_fs.is_some() {
            self.pcie.add_virtio_fs();
        }
        self.nvme.reset_registers_keep_disks();
        let camera = self.xhci.camera_enabled();
        let gamepad = self.xhci.gamepad_enabled();
        self.xhci = XhciController::new();
        if gamepad {
            self.xhci.enable_gamepad();
        }
        if camera {
            self.xhci.enable_camera();
        }
        if let Some(hda) = self.hda.as_mut() {
            hda.reset_runtime_state();
        }
        self.ramfb = Ramfb::new();
        self.flash_vars.reset_runtime_state();
        if let Some(dev) = self.pci_boot_media.as_mut() {
            dev.reset_runtime_state();
        }
        if let Some(dev) = self.virtio_net.as_mut() {
            dev.reset_runtime_state();
        }
        if let Some(dev) = self.virtio_gpu.as_mut() {
            dev.reset_runtime_state();
        }
        if let Some(dev) = self.second_display.as_mut() {
            dev.reset_runtime_state();
        }
        if let Some(dev) = self.virtio_console.as_mut() {
            dev.reset_runtime_state();
        }
        if let Some(dev) = self.virtio_fs.as_mut() {
            dev.reset_runtime_state();
        }
        if let Some(ppi) = self.tpm_ppi.as_mut() {
            ppi.reset_runtime_state();
        }
        self.pending_msix.clear();
        self.pending_spi_levels.clear();
        if pci_boot_media_irq_was_high {
            self.pending_spi_levels
                .push((machine::spi_to_intid(machine::SPI_PCIE_INTA), false));
        }
        self.acpi_ged.reset(&mut self.pending_spi_levels);
        if let Some(gpio) = self.wake_gpio.as_mut() {
            gpio.reset(&mut self.pending_spi_levels);
        }
        // The interrupt-IN endpoints are re-armed from scratch after reset;
        // start report pacing fresh (the configured interval is preserved).
        self.xhci_dci3_last_emission = None;
        self.xhci_dci5_last_emission = None;
        self.publish_virtio_gpu_control_notify();
        Ok(())
    }
}

/// The root complex for these devices. The virtio-gpu layout follows the device
/// actually built: 3D graphics that failed to start leave a 2D device.
pub(crate) fn pcie_config(
    devices: &VirtPlatformDeviceConfig,
    virtio_gpu: Option<&VirtioPciGpu>,
) -> PcieEcamConfig {
    PcieEcamConfig {
        xhci_present: devices.xhci_present,
        hda_present: devices.hda_present,
        virtio_blk_present: devices.virtio_boot_media_present,
        virtio_net_present: devices.virtio_net_present,
        virtio_gpu_present: devices.virtio_gpu_present,
        second_display_present: devices.second_display_present,
        virtio_console_present: devices.virtio_console_present,
        virtio_gpu_pci_device_id: devices.virtio_gpu_pci_device_id,
        virtio_gpu_3d_enabled: virtio_gpu.is_some_and(VirtioPciGpu::has_3d_backend),
    }
}
