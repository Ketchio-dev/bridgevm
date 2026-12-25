//! `--launch-spec`: the app's launch path. Runs the VMM helper for the VM the manifest names.
//!
//! The app owns the run over stdin and stdout. On stdin the runner reads the 32-byte key of the
//! vTPM state, when there is one, and then see `owner`. On stdout it writes one JSON `Event` a line.

use anyhow::{Context, Result};
use bridgevm_hvf_runtime::{
    prepare, report, run_prepared_vm, start_swtpm, HelperEvent, LaunchManifest, PreparedVm,
    VtpmConfig,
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
    // Unbuffered: no copy of the key stays behind.
    let mut input = File::from(std::io::stdin().as_fd().try_clone_to_owned()?);
    let mut key = [0; 32];
    if args.typed.helper_vtpm_state.is_some() {
        input.read_exact(&mut key).context("read the vTPM key")?;
    }
    owner::watch(input);
    let failure = match prepare(manifest, "hvf-runner --owned-runtime-stdio") {
        Err(error) => {
            report(format_args!("launch refused: {error}"));
            Some("mediaAdmissionFailed")
        }
        Ok(prepared) => {
            emit(Event::Ready {});
            run_vm(&prepared, args, helper, key)
        }
    };
    emit(Event::Complete { failure });
    // The app shows how its last run ended.
    failure.map_or(Ok(()), |failure| Err(anyhow::anyhow!(failure)))
}

/// Runs swtpm and the helper for one VM; both are gone when it returns.
fn run_vm(
    prepared: &PreparedVm,
    args: &crate::Args,
    helper: &Path,
    key: [u8; 32],
) -> Option<&'static str> {
    let rollback = args.typed.helper_rollback_dir.as_deref();
    let suspend_state = args.typed.helper_suspend_state.as_deref();
    // What a killed session left; a suspended one continues on its copies.
    discard_rollback(rollback, suspend_state);
    let mut launch = options::build(args, helper);
    let evidence = args.typed.helper_evidence_dir.clone().unwrap_or_default();
    // The helper's live input file, which the app creates.
    let owner = owner::Owner::new(evidence.join("input.ctl"));
    let mut failure = "startupFailed";
    let result = (|| -> Result<()> {
        let mut _swtpm = None;
        if let Some((state_dir, swtpm_bin)) = args
            .typed
            .helper_vtpm_state
            .clone()
            .zip(args.typed.helper_swtpm_bin.clone())
        {
            let config = VtpmConfig {
                state_dir,
                swtpm_bin,
                state_key: key,
            };
            let process = start_swtpm(&config, &|| owner.cancels())?;
            launch.swtpm_sockets =
                Some((process.data_socket.clone(), process.control_socket.clone()));
            _swtpm = Some(process);
        }
        std::fs::create_dir_all(evidence.join("ramfb")).context("create evidence dir")?;
        failure = "helperFailed";
        run_prepared_vm(
            prepared,
            &launch,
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
    discard_rollback(rollback, suspend_state);
    let error = result.err()?;
    report(format_args!("runtime failed: {error:#}"));
    (!owner.cancels()).then_some(failure)
}

/// Rollback mode: drop the session's copies of the disk and UEFI variables,
/// unless Windows is suspended on them, and the shared folder's state that
/// describes that disk. Only these go, then the directory if nothing else is
/// in it.
fn discard_rollback(directory: Option<&Path>, suspend_state: Option<&Path>) {
    let Some(directory) = directory else {
        return;
    };
    if suspend_state.is_some_and(Path::exists) {
        return;
    }
    for name in [
        "disk.raw",
        "vars.fd",
        "vars.fd.share-sync",
        "vars.fd.share-sync-puts",
    ] {
        let _ = std::fs::remove_file(directory.join(name));
    }
    let _ = std::fs::remove_dir(directory);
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
    fn a_rollback_sessions_copies_go_unless_windows_is_suspended_on_them() {
        let root = std::env::temp_dir().join(format!("bridgevm-rollback-{}", std::process::id()));
        let (directory, state) = (root.join("rollback"), root.join("suspend.state"));
        std::fs::create_dir_all(&directory).unwrap();
        for name in [
            "disk.raw",
            "vars.fd",
            "vars.fd.share-sync",
            "vars.fd.share-sync-puts",
        ] {
            std::fs::write(directory.join(name), b"copy").unwrap();
        }
        std::fs::write(&state, b"state").unwrap();
        discard_rollback(None, Some(&state));
        discard_rollback(Some(&directory), Some(&state));
        assert!(directory.join("disk.raw").exists());
        std::fs::remove_file(&state).unwrap();
        discard_rollback(Some(&directory), Some(&state));
        assert!(!directory.exists());
        std::fs::remove_dir_all(&root).unwrap();
    }
}
