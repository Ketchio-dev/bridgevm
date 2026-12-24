//! Prepared media remains borrowed through every helper's observed teardown.

use crate::owned_child::OwnedChild;
use crate::{spawn_helper, ChildRole, HelperLaunch, PreparedVm, RuntimeControl, RuntimeError};
use bridgevm_hvf::snapshot_pair::managed::LockedPair;
use std::fs::{File, OpenOptions};
use std::io::Write;
use std::path::Path;

/// Exit code by which the helper reports a guest-requested SYSTEM_RESET.
/// The other side of this contract is the probe's `RESET_EXIT_CODE`.
const RESET_EXIT_CODE: i32 = 42;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RunTermination {
    Completed,
    Cancelled,
}

/// Runs the VM until its guest turns off, a new helper for every guest restart.
pub fn run_prepared_vm(
    prepared: &PreparedVm,
    launch: &HelperLaunch,
    control: &RuntimeControl<'_>,
) -> Result<RunTermination, RuntimeError> {
    let io = |context| move |source| RuntimeError::Io { context, source };
    let mut generation = 0;
    while !control.is_cancelled() {
        let child =
            spawn_helper(prepared.manifest(), launch, generation).map_err(io("spawn VM helper"))?;
        // No fallible work may separate spawn from ownership transfer.
        let mut child = OwnedChild::adopt(child, ChildRole::Helper, Some(generation), control);
        let exit = child.wait(control).map_err(io("wait for VM helper"))?;
        let reset_requested = exit.status.code() == Some(RESET_EXIT_CODE);
        if exit.cancelled || !(reset_requested || exit.status.success()) {
            sync_after_unclean_exit(prepared, launch);
        }
        if exit.cancelled || control.is_cancelled() {
            break;
        }
        if !reset_requested {
            if exit.status.success() {
                return Ok(RunTermination::Completed);
            }
            let status = std::io::Error::other(format!("exit status {}", exit.status));
            return Err(io("VM helper failed")(status));
        }
        // The next helper must read what this one wrote, even after a power loss.
        sync_media(prepared).map_err(io("flush storage before reset"))?;
        generation += 1;
    }
    Ok(RunTermination::Cancelled)
}

/// A helper that did not end by itself through its own stop save (it was
/// cancelled, failed or was killed) may have acknowledged a guest FLUSH after
/// F_BARRIERFSYNC and died before the F_FULLFSYNC it owed. A failure is
/// reported as the helper reports a failed final save.
fn sync_after_unclean_exit(prepared: &PreparedVm, launch: &HelperLaunch) {
    if sync_media(prepared).is_err() {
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
            eprintln!("selected VM media not resolved ({error}); syncing the logical files");
            logical
        }
    };
    let mut result = Ok(());
    for path in paths {
        if let Err(error) = File::open(path).and_then(|file| file.sync_all()) {
            let path = path.display();
            eprintln!("flush storage after the VM helper stopped: {path}: {error}");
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
        eprintln!("{LINE}");
        return;
    };
    let written = OpenOptions::new()
        .append(true)
        .open(surfaces.evidence_dir.join("run.log"))
        .and_then(|mut log| writeln!(log, "\n{LINE}"));
    if let Err(error) = written {
        eprintln!("{LINE} (run.log: {error})");
    }
}

#[cfg(test)]
#[path = "controlled_run_tests.rs"]
mod tests;
