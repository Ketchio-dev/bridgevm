//! `--launch-spec`: the app's launch path. Runs the VMM helper for the VM the manifest names.
//!
//! The app owns the run over stdin and stdout. On stdin the runner reads the 32-byte key of the
//! vTPM state, when there is one, and then see `owner`. On stdout it writes one JSON `Event` a line.

use anyhow::{Context, Result};
use bridgevm_hvf_runtime::{
    prepare, report, run_prepared_vm, HelperEvent, HelperLaunch, LaunchManifest, PreparedVm,
};
use std::fs::File;
use std::io::Read;
use std::os::fd::AsFd;
use std::path::Path;

#[path = "launch_spec_args.rs"]
mod spec_args;
pub(crate) use spec_args::LaunchSpecArgs;
#[path = "launch_spec_options.rs"]
mod options;
#[path = "owner.rs"]
mod owner;

/// The app decodes these as `HvfOwnedRunEvent`.
#[derive(serde::Serialize)]
#[serde(rename_all = "camelCase")]
enum Event {
    /// The media is leased and the run begins.
    Ready {},
    HelperStarted {
        pid: u32,
        generation: u64,
    },
    HelperReaped {},
    /// The last event: every child is gone and the media is free. `failure` says what ended the
    /// run other than the guest or a stop.
    Complete {
        failure: Option<&'static str>,
    },
}

/// The app's death closes the pipe; `owner` notices that on stdin.
fn emit(event: Event) {
    use std::io::Write;
    let line = serde_json::to_string(&event).expect("events are plain data");
    let _ = writeln!(std::io::stdout(), "{line}");
}

pub(crate) fn run_launch_spec(spec: &str, args: &crate::Args) -> Result<()> {
    let text =
        std::fs::read_to_string(spec).with_context(|| format!("read launch manifest {spec}"))?;
    let manifest = LaunchManifest::parse(&text)?;
    let Some(helper) = &args.typed.helper else {
        prepare(manifest, "hvf-runner --launch-spec").context("launch refused")?;
        println!("launch manifest accepted: images can be leased");
        return Ok(());
    };
    let mut input = File::from(std::io::stdin().as_fd().try_clone_to_owned()?);
    // Read into the buffer that is cleared when the launch is dropped.
    let mut launch = options::build(args, helper);
    if let Some(tpm) = &mut launch.tpm {
        let key = tpm.key.insert(vec![0; 32]);
        input.read_exact(key).context("read the vTPM key")?;
    }
    owner::watch(input);
    let failure = match prepare(manifest, "hvf-runner --owned-runtime-stdio") {
        Err(error) => {
            report(format_args!("launch refused: {error}"));
            Some("mediaAdmissionFailed")
        }
        Ok(prepared) => {
            emit(Event::Ready {});
            run_vm(&prepared, args, &launch)
        }
    };
    emit(Event::Complete { failure });
    // The app shows how its last run ended.
    failure.map_or(Ok(()), |failure| Err(anyhow::anyhow!(failure)))
}

/// Runs the helper for one VM; it is gone when this returns.
fn run_vm(
    prepared: &PreparedVm,
    args: &crate::Args,
    launch: &HelperLaunch,
) -> Option<&'static str> {
    let rollback = args.typed.helper_rollback_dir.as_deref();
    let suspend_state = args.typed.helper_suspend_state.as_deref();
    // What a killed session left; a suspended one continues on its copies.
    if let Err(error) = discard_rollback(rollback, suspend_state) {
        report(format_args!("rollback cleanup failed: {error}"));
        return Some("rollbackCleanupFailed");
    }
    let evidence = args.typed.helper_evidence_dir.clone().unwrap_or_default();
    // The helper's live input file, which the app creates.
    let owner = owner::Owner::new(evidence.join("input.ctl"));
    let mut failure = "startupFailed";
    let result = (|| -> Result<()> {
        std::fs::create_dir_all(evidence.join("ramfb")).context("create evidence dir")?;
        failure = "helperFailed";
        run_prepared_vm(
            prepared,
            launch,
            &|| owner.cancels(),
            &|event| match event {
                HelperEvent::Started { pid, generation } => {
                    owner.helper_running.set(true);
                    emit(Event::HelperStarted { pid, generation });
                }
                HelperEvent::Reaped => {
                    owner.helper_running.set(false);
                    emit(Event::HelperReaped {});
                }
            },
        )?;
        Ok(())
    })();
    let _ = discard_rollback(rollback, suspend_state);
    let error = result.err()?;
    report(format_args!("runtime failed: {error:#}"));
    (!owner.cancels()).then_some(failure)
}

/// Rollback mode: drop the session's copies of the disk and UEFI variables,
/// unless Windows is suspended on them, and the shared folder's state that
/// describes that disk. Only these go, then the directory if nothing else is
/// in it.
fn discard_rollback(directory: Option<&Path>, suspend_state: Option<&Path>) -> std::io::Result<()> {
    let Some(directory) = directory else {
        return Ok(());
    };
    if let Some(state) = suspend_state {
        if state.try_exists()? {
            return Ok(());
        }
    }
    // The helper reuses any surviving copies. Try every file even on best-effort exit cleanup.
    let mut result = Ok(());
    for name in [
        "disk.raw",
        "vars.fd",
        "vars.fd.share-sync",
        "vars.fd.share-sync-puts",
        "vars.fd.share-sync-copies",
    ] {
        if let Err(error) = std::fs::remove_file(directory.join(name)) {
            if error.kind() != std::io::ErrorKind::NotFound {
                result = Err(error);
            }
        }
    }
    let _ = std::fs::remove_dir(directory);
    result
}

/// The repo firmware in a checkout; the app bundle passes --helper-firmware.
fn default_firmware_code() -> std::path::PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../crates/bridgevm-hvf/firmware/edk2-aarch64-secure-code.fd")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cold_start_requires_removable_copies_and_a_known_suspend_state() {
        let root = std::env::temp_dir().join(format!("bridgevm-cold-{}", std::process::id()));
        let directory = root.join("rollback");
        std::fs::create_dir_all(&directory).unwrap();
        let disk = directory.join("disk.raw");
        std::fs::write(&disk, b"old session").unwrap();
        // A regular file in place of the state parent causes a lookup error, not absence.
        let state = disk.join("suspend.state");
        assert!(discard_rollback(Some(&directory), Some(&state)).is_err());
        assert_eq!(std::fs::read(&disk).unwrap(), b"old session");
        // An unremovable entry must not be silently passed on or recursively deleted.
        let vars = directory.join("vars.fd");
        std::fs::create_dir(&vars).unwrap();
        assert!(discard_rollback(Some(&directory), Some(&root.join("suspend.state"))).is_err());
        std::fs::remove_dir(vars).unwrap();
        std::fs::remove_dir(directory).unwrap();
        std::fs::remove_dir(root).unwrap();
    }

    #[test]
    fn a_rollback_sessions_copies_go_unless_windows_is_suspended_on_them() {
        let root = std::env::temp_dir().join(format!("bridgevm-rollback-{}", std::process::id()));
        let (directory, state) = (root.join("rollback"), root.join("suspend.state"));
        std::fs::create_dir_all(&directory).unwrap();
        for name in [
            "disk.raw",
            "vars.fd",
            "vars.fd.share-sync",
            "vars.fd.share-sync-puts",
            "vars.fd.share-sync-copies",
        ] {
            std::fs::write(directory.join(name), b"copy").unwrap();
        }
        std::fs::write(&state, b"state").unwrap();
        discard_rollback(None, Some(&state)).unwrap();
        discard_rollback(Some(&directory), Some(&state)).unwrap();
        assert!(directory.join("disk.raw").exists());
        std::fs::remove_file(&state).unwrap();
        discard_rollback(Some(&directory), Some(&state)).unwrap();
        assert!(!directory.exists());
        std::fs::remove_dir_all(&root).unwrap();
    }
}
