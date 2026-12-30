//! Suspend to disk (`SUSPEND` on input.ctl) and the resume at the next start.
//!
//! `BRIDGEVM_SUSPEND_STATE` names the VM's suspend file. SUSPEND stops every
//! vCPU as a pause does, finishes the disk work in flight, makes the disks
//! durable and writes guest RAM and the machine's state (checkpoint/
//! saved_vm.rs); then the process ends without running the guest again. When
//! any of that fails, the VM runs on.
//!
//! A start that finds the file rebuilds the same VM and continues it. The
//! file goes before the first guest instruction: from then on the disks move
//! ahead of it, and replaying it would corrupt them. A file that cannot be
//! used (other disk contents, settings or BridgeVM version) is kept, and the
//! start is refused with a `BVSUSPEND refused` line before any vCPU runs.

use crate::probe_config::ProbeConfig;
use crate::*;
use bridgevm_hvf::checkpoint::{self, DiskStamp, SavedVm, SavedVmFile, VcpuRegisterBundle};
use bridgevm_hvf::snapshot_pair::managed::runtime::RuntimeLease;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::mpsc::{channel, Receiver, Sender};
use std::sync::{Arc, Mutex, PoisonError};

const CPU_TIMEOUT: Duration = Duration::from_secs(10);
const LINK_DOWN: Duration = Duration::from_secs(1);

/// Whether the saved VM has no console device.
pub(crate) fn saved_without_console(path: &Path) -> bool {
    SavedVmFile::open(path)
        .is_ok_and(|file| file.state.shape.contains("virtio_console_present: false"))
}

/// Gives back the space of a save that was killed; this process owns the VM.
pub(crate) fn remove_unfinished(config: &ProbeConfig) {
    if let Some(path) = &config.suspend_state {
        let _ = std::fs::remove_file(checkpoint::staged_path(path));
    }
}

/// What a resume needs to be the same VM: CPUs, RAM and devices.
fn shape(config: &ProbeConfig) -> String {
    let mut devices = config.platform_cfg.devices;
    // The battery's reading changes; only having one is part of the machine.
    let battery = devices.host_power.take().is_some();
    format!(
        "cpus={} ram={} battery={battery} data_disks={}{} {devices:?}",
        config.smp_cpus,
        config.ram_size,
        config.media.data_disks.len(),
        if config.linux_share.is_some() { " shared_folder" } else { "" },
    )
}

/// Every disk the guest writes to, and the disc and installer ISO it reads.
fn disk_stamps(media: &VirtBootMediaConfig, platform: &VirtPlatform) -> io::Result<Vec<DiskStamp>> {
    let disks = media.nvme_disk.iter().chain(&media.nvme_target);
    disks
        .map(|disk| disk.path.as_path())
        .chain(media.data_disks.iter().map(PathBuf::as_path))
        .chain(platform.disc_path())
        .chain(media.installer_iso_path.as_deref())
        .map(DiskStamp::of)
        .collect()
}

/// Why this VM can't be suspended at all.
fn unsupported(platform: &VirtPlatform, config: &ProbeConfig) -> Option<&'static str> {
    // The saved register bundle does not include EL2.
    if config.platform_cfg.fdt.nested_virtualization {
        return Some("turn off nested virtualization before suspending this VM");
    }
    let media = &config.media;
    if config.virtio_gpu_3d {
        return Some("a VM with 3D graphics can't be suspended");
    }
    let overlay = |disk: &WritableMedia| !disk.write_back;
    if platform.nvme_second_namespace_disk_len().is_some() && media.nvme_target.is_none()
        || media.nvme_disk.iter().chain(&media.nvme_target).any(overlay)
    {
        // Its writes live in this process only.
        return Some("the Guest Tools drive is attached; restart Windows first");
    }
    None
}

/// Every vCPU is stopped: the registers the secondaries' own threads read
/// (`None` for one that is off), and the guest's counter.
pub(crate) struct StoppedCpus {
    pub(crate) secondaries: Vec<Option<VcpuRegisterBundle>>,
    pub(crate) guest_count: u64,
}

/// Save the VM, whose vCPUs are all stopped, to `path`.
///
/// # Safety
/// The calling thread owns `vcpu`, outside `hv_vcpu_run`, and `ram` is the
/// whole mapped guest RAM.
pub(crate) unsafe fn save(
    path: &Path,
    config: &ProbeConfig,
    vcpu: HvVcpuT,
    cpus: StoppedCpus,
    owner: &Mutex<RuntimeLease>,
    platform: &mut VirtPlatform,
    ram: &mut MappedRam,
) -> io::Result<()> {
    if let Some(reason) = unsupported(platform, config) {
        return Err(io::Error::other(reason));
    }
    if sme_visible(vcpu) {
        return Err(io::Error::other("the guest's CPU has SME, whose state a save leaves out"));
    }
    platform.finish_shared_folder(ram)?;
    platform.finish_nvme_io(ram)?;
    let vcpus = std::iter::once(Some(VcpuRegisterBundle::capture(vcpu)?))
        .chain(cpus.secondaries)
        .collect();
    let gic = checkpoint::capture_gic_state()?;
    // The stop writes the same bytes again; a kill before it changes nothing.
    owner
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .persist_vars(platform.flash_vars_image())?;
    // Last: nothing may fail after this but the file write, and a guest that
    // runs on keeps using the TPM.
    platform.save_tpm_volatile()?;
    let saved = SavedVm {
        shape: shape(config),
        // After the flush: nothing writes to the disks from here on.
        disks: disk_stamps(&config.media, platform)?,
        disc: platform.disc_path().map(Path::to_owned),
        vars: checkpoint::file_digest(&config.media.flash_vars.path)?,
        guest_count: cpus.guest_count,
        vcpus,
        gic,
        devices: platform.snapshot_state(),
    };
    // SAFETY: the vCPUs are stopped and the caller holds the platform, whose
    // lock every device thread takes to touch guest RAM.
    let bytes = std::slice::from_raw_parts(ram.ptr, ram.len);
    if config.suspend_state.as_deref() == Some(path) {
        saved.save_with_progress(path, bytes, |percent| println!("BVSUSPEND memory={percent}"))
    } else {
        // A live snapshot reports its own progress and leaves the VM running.
        saved.save(path, bytes)
    }
}

/// For a snapshot of the running VM, whose vCPUs are all stopped: `save` its
/// state (which makes the disks durable), then clone the disk and the UEFI
/// variables beside it, and move the TPM's part of the state there from
/// `tpm_state`: once Windows runs on, its restart or a suspend would use up or
/// replace that file. The clones keep the length and modification time the
/// state names, so restored they are the disks it continues on. On an error
/// nothing is left behind.
pub(crate) fn copy_disks(
    media: &VirtBootMediaConfig,
    tpm_state: Option<&Path>,
    directory: &Path,
    save: impl FnOnce() -> io::Result<()>,
) -> io::Result<()> {
    if !media.data_disks.is_empty() || media.nvme_target.is_some() {
        // A snapshot holds one disk; Windows' memory would not fit the others.
        return Err(io::Error::other("the VM has data disks"));
    }
    let disk = media
        .nvme_disk
        .as_ref()
        .ok_or_else(|| io::Error::other("the VM has no disk"))?;
    std::fs::create_dir_all(directory)?;
    let copies = [
        (disk.path.as_path(), directory.join("disk.raw")),
        (media.flash_vars.path.as_path(), directory.join("vars.fd")),
    ];
    let result = save().and_then(|()| {
        copies.iter().try_for_each(|(from, to)| {
            // Only a clone is quick enough to wait for with the VM stopped.
            bridgevm_hvf::snapshot_pair::clone_file(from, to)
                .ok_or_else(|| io::Error::other("the VM's drive can't clone files"))
        })?;
        tpm_state.map_or(Ok(()), |state| {
            std::fs::rename(state.join("tpm2-00.volatilestate"), directory.join("tpm"))
        })
    });
    if result.is_err() {
        for (_, copy) in &copies {
            let _ = std::fs::remove_file(copy);
        }
        let _ = std::fs::remove_file(directory.join("suspend.state"));
    }
    result
}

/// A loaded suspend file whose vCPUs still have to be set.
pub(crate) struct Resume {
    path: PathBuf,
    state: SavedVm,
    started: Instant,
}

/// Load the suspend file into zeroed guest RAM and the fresh devices, when
/// there is one. An error means this start must not run the guest.
pub(crate) fn load(
    config: &ProbeConfig,
    platform: &mut VirtPlatform,
    ram: &mut [u8],
) -> io::Result<Option<Resume>> {
    let Some(path) = config.suspended().map(Path::to_owned) else {
        return Ok(None);
    };
    let started = Instant::now();
    let file = SavedVmFile::open(&path)?;
    if file.state.shape != shape(config) {
        println!("BVSUSPEND shape saved: {}", file.state.shape);
        println!("BVSUSPEND shape now:   {}", shape(config));
        return Err(io::Error::other("the VM's settings changed since it was suspended"));
    }
    if let Some(disc) = &file.state.disc {
        let inserted = platform.insert_disc(disc);
        let missing = inserted.is_err();
        crate::boot_media_setup::report_disc(Some(disc), inserted);
        if missing {
            let disc = disc.display();
            return Err(io::Error::other(format!("a file the VM uses is missing: {disc}")));
        }
    }
    if file.state.disks != disk_stamps(&config.media, platform)? {
        return Err(io::Error::other("the VM's disk changed since it was suspended"));
    }
    if file.state.vars != checkpoint::file_digest(&config.media.flash_vars.path)? {
        return Err(io::Error::other(
            "the VM's UEFI variables changed since it was suspended",
        ));
    }
    file.read_ram(ram)?;
    // The devices assert that they know their part. A snapshot of a running VM
    // can be older than this BridgeVM: refuse it instead of dying.
    let devices = std::panic::AssertUnwindSafe(|| platform.restore_state(&file.state.devices));
    std::panic::catch_unwind(devices)
        .map_err(|_| io::Error::other("another version of BridgeVM saved the VM"))?;
    Ok(Some(Resume {
        path,
        state: file.state,
        started,
    }))
}

/// One secondary's part of a resume. Its thread creates the vCPU and says so
/// on `ready`, waits for `go` (Apple restores the GIC only once every vCPU
/// exists), sets its registers and reports on `ready` again.
pub(crate) struct SecondaryResume {
    registers: VcpuRegisterBundle,
    ready: Sender<io::Result<()>>,
    go: Receiver<()>,
}

impl SecondaryResume {
    /// On the vCPU's own thread. False when the resume was given up.
    pub(crate) fn run(self, vcpu: HvVcpuT) -> bool {
        if self.ready.send(Ok(())).is_err() || self.go.recv().is_err() {
            return false;
        }
        let set = self.registers.restore(vcpu);
        let ok = set.is_ok();
        self.ready.send(set).is_ok() && ok
    }
}

/// The last step before the guest's first instruction, after everything else
/// that can fail: the suspend file goes for good, so not even a crash right
/// after it can resume the guest twice. On an error the next start tries again.
fn commit(path: &Path, platform: &mut VirtPlatform) -> io::Result<()> {
    checkpoint::discard(path)?;
    // Second: a suspend file without the TPM's part could never be resumed. The
    // TPM's part alone does no harm, because a start that is no resume ignores it.
    if let Err(error) = platform.drop_saved_tpm_volatile() {
        println!("the TPM's saved state was not removed: {error}");
    }
    Ok(())
}

impl Resume {
    /// Create the secondaries that were on, restore the GIC and every vCPU,
    /// then drop the suspend file and continue the guest's counter.
    ///
    /// # Safety
    /// The calling thread owns `vcpu`; no vCPU has run.
    pub(crate) unsafe fn finish(
        self,
        vcpu: HvVcpuT,
        secondaries: Option<&SecondaryVcpuSet>,
        platform: &Arc<Mutex<VirtPlatform>>,
    ) -> io::Result<()> {
        let controls = secondaries.map_or(&[][..], |set| set.shared.controls.as_slice());
        let mut states = self.state.vcpus.into_iter();
        let primary = states
            .next()
            .flatten()
            .ok_or_else(|| io::Error::other("the suspend file has no vCPU0"))?;
        let mut waiting = Vec::new();
        for (control, registers) in controls.iter().zip(states) {
            let Some(registers) = registers else { continue };
            let (ready, reports) = channel();
            let (start, go) = channel();
            control.resume_with(SecondaryResume { registers, ready, go });
            waiting.push((control.index, reports, start));
        }
        let report = |index: u64, reports: &Receiver<io::Result<()>>| {
            reports
                .recv_timeout(CPU_TIMEOUT)
                .unwrap_or_else(|_| Err(io::Error::other(format!("vCPU{index} did not start"))))
        };
        for (index, reports, _) in &waiting {
            report(*index, reports)?;
        }
        checkpoint::restore_gic_state(&self.state.gic)?;
        primary.restore(vcpu)?;
        crate::pause_gate::GATE.hold_secondaries();
        for (_, _, start) in &waiting {
            let _ = start.send(());
        }
        for (index, reports, _) in &waiting {
            report(*index, reports)?;
        }
        commit(&self.path, &mut lock_platform(platform, HoldSite::Automation))?;
        // Every vCPU takes the offset at the gate, before its first run.
        crate::pause_gate::GATE.continue_from(self.state.guest_count, crate::host_time_ticks());
        crate::pause_gate::GATE.release_secondaries();
        replug_network(platform);
        println!(
            "BVSUSPEND resumed ms={} cpus={}",
            self.started.elapsed().as_millis(),
            waiting.len() + 1
        );
        Ok(())
    }
}

/// The host ends of the guest's connections ended with the old process. The guest's network link
/// goes down for a second, so its apps can notice and connect again.
fn replug_network(platform: &Arc<Mutex<VirtPlatform>>) {
    lock_platform(platform, HoldSite::Automation).set_virtio_net_link(false);
    let platform = Arc::clone(platform);
    std::thread::spawn(move || {
        std::thread::sleep(LINK_DOWN);
        lock_platform(&platform, HoldSite::Automation).set_virtio_net_link(true);
        // vCPU0 delivers the interrupt; an idle guest may not leave on its own.
        if let Some(wake) = bridgevm_hvf::net_nat::NET_RX_HOOK.get() {
            wake();
        }
    });
}

#[cfg(test)]
#[path = "suspend_tests.rs"]
mod tests;
