//! Runs a prepared VM: one helper process per guest boot.

use crate::owned_child::OwnedChild;
use crate::{spawn_helper, HelperLaunch, PreparedVm, RuntimeError};
use bridgevm_hvf::snapshot_pair::managed::LockedPair;
use std::fs::{File, OpenOptions};
use std::io::Write;
use std::path::Path;

/// Exit code by which the helper reports a guest-requested SYSTEM_RESET.
/// The other side of this contract is the probe's `RESET_EXIT_CODE`.
const RESET_EXIT_CODE: i32 = 42;

pub enum HelperEvent {
    Started { pid: u32, generation: u64 },
    Reaped,
}

/// Runs the VM until its guest turns off or `cancelled` is true, with a new helper for every guest
/// restart. No helper is left when it returns.
pub fn run_prepared_vm(
    prepared: &PreparedVm,
    launch: &HelperLaunch,
    cancelled: &dyn Fn() -> bool,
    observe: &dyn Fn(HelperEvent),
) -> Result<(), RuntimeError> {
    let io = |context| move |source| RuntimeError::Io { context, source };
    if let Some(tpm) = &launch.tpm {
        crate::swtpm_leftover::stop_orphaned_holder(&tpm.dir);
    }
    let mut generation = 0;
    while !cancelled() {
        // The VM runs without a data disk that is missing at its start.
        let surfaces = launch.surfaces.iter();
        let data_disks: Vec<&Path> = surfaces
            .flat_map(|surfaces| surfaces.data_disks.iter().map(|disk| disk.as_path()))
            .filter(|disk| disk.exists())
            .collect();
        let child =
            spawn_helper(prepared.manifest(), launch, generation).map_err(io("spawn VM helper"))?;
        let mut child = OwnedChild::helper(child);
        let pid = child.child.id();
        observe(HelperEvent::Started { pid, generation });
        let (status, stopped) = child.wait(cancelled).map_err(io("wait for VM helper"))?;
        observe(HelperEvent::Reaped);
        let reset = status.code() == Some(RESET_EXIT_CODE);
        if stopped || !(reset || status.success()) {
            sync_after_unclean_exit(prepared, launch, &data_disks);
        }
        if stopped {
            break;
        }
        if !reset {
            if status.success() {
                break;
            }
            let status = std::io::Error::other(status.to_string());
            return Err(io("VM helper failed")(status));
        }
        // The next helper must read what this one wrote, even after a power loss.
        sync_media(prepared).map_err(io("flush storage before reset"))?;
        generation += 1;
    }
    Ok(())
}

/// A helper that did not end by itself through its own stop save (it was
/// cancelled, failed or was killed) may have acknowledged a guest FLUSH after
/// F_BARRIERFSYNC and died before the F_FULLFSYNC it owed. A failure is
/// reported as the helper reports a failed final save. Between two helpers of a
/// restart, the first has already synced its data disks at its stop.
fn sync_after_unclean_exit(prepared: &PreparedVm, launch: &HelperLaunch, data_disks: &[&Path]) {
    let media = sync_media(prepared);
    let data = sync_files(data_disks);
    if media.is_err() || data.is_err() {
        report_final_save_failed(launch);
    }
}

/// F_FULLFSYNC (`sync_all` on macOS) of the disk and UEFI variables the helper
/// used: the pair's selected generation, which after a snapshot restore is not
/// the logical path. The writer leases `prepare` holds keep a restore from
/// changing it here.
fn sync_media(prepared: &PreparedVm) -> std::io::Result<()> {
    let manifest = prepared.manifest();
    let logical = [Path::new(manifest.disk()), Path::new(manifest.uefi_vars())];
    // The pair is held through the sync: its paths are valid only while it lives.
    let selected =
        LockedPair::open(logical[0], logical[1]).and_then(|pair| Ok((pair.paths()?, pair)));
    let paths = match &selected {
        Ok(((disk, vars), _pair)) => [disk.as_path(), vars.as_path()],
        Err(error) => {
            // F_FULLFSYNC flushes the drive's cache, which settles what the
            // helper's barrier syncs left there on that drive.
            crate::report(format_args!(
                "selected VM media not resolved ({error}); syncing the logical files"
            ));
            logical
        }
    };
    sync_files(&paths)
}

fn sync_files(paths: &[&Path]) -> std::io::Result<()> {
    let mut result = Ok(());
    for path in paths {
        if let Err(error) = File::open(path).and_then(|file| file.sync_all()) {
            let path = path.display();
            crate::report(format_args!(
                "flush storage after the VM helper stopped: {path}: {error}"
            ));
            result = Err(error);
        }
    }
    result
}

/// The helper's own line for a failed final save, in the run.log the app
/// reads (vm_process.rs), on a line of its own even after a killed helper's
/// partial last line.
fn report_final_save_failed(launch: &HelperLaunch) {
    const LINE: &str = "BVSTORAGE final-save-failed";
    let Some(surfaces) = &launch.surfaces else {
        crate::report(LINE);
        return;
    };
    let written = OpenOptions::new()
        .append(true)
        .open(surfaces.evidence_dir.join("run.log"))
        .and_then(|mut log| writeln!(log, "\n{LINE}"));
    if let Err(error) = written {
        crate::report(format_args!("{LINE} (run.log: {error})"));
    }
}

#[cfg(test)]
#[path = "run_tests.rs"]
mod tests;
