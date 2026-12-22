//! Both frontends share the same helper/TPM teardown and borrowed media lifetime.
use anyhow::{Context, Result};
use bridgevm_hvf_runtime::{
    run_prepared_vm, start_swtpm_controlled, ControlledRun, PreparedVm, RuntimeControl, VtpmConfig,
};
use std::path::Path;
pub(crate) fn execute(
    prepared: &PreparedVm,
    args: &crate::Args,
    helper: &Path,
    state_key: Option<Vec<u8>>,
    control: &RuntimeControl<'_>,
) -> (
    Result<ControlledRun>,
    Result<Option<std::process::ExitStatus>, bridgevm_hvf_runtime::RuntimeError>,
) {
    let mut launch = super::options::build(args, helper);
    // What a killed session left; a suspended one continues on its copies.
    discard_rollback(
        args.typed.helper_rollback_dir.as_deref(),
        args.typed.helper_suspend_state.as_deref(),
    );
    let mut swtpm = None;
    let result = (|| -> Result<_> {
        if let Some(state_dir) = &args.typed.helper_vtpm_state {
            let mut config = VtpmConfig {
                state_dir: state_dir.clone(),
                swtpm_bin: args
                    .typed
                    .helper_swtpm_bin
                    .clone()
                    .unwrap_or_else(|| "/opt/homebrew/bin/swtpm".into()),
                state_key,
            };
            let process = start_swtpm_controlled(&config, control);
            if let Some(key) = config.state_key.as_mut() {
                key.fill(0);
            }
            let process = process
                .map_err(anyhow::Error::new)
                .context("vTPM start failed")?;
            launch.swtpm_sockets = Some((
                process.data_socket().to_path_buf(),
                process.control_socket().to_path_buf(),
            ));
            swtpm = Some(process);
        }
        if control.is_cancelled() {
            return run_prepared_vm(prepared, &launch, Path::new(""), 0, control)
                .map_err(|error| anyhow::anyhow!("VM cancelled: {error}"));
        }
        if let Some(surfaces) = &launch.surfaces {
            std::fs::create_dir_all(surfaces.evidence_dir.join("ramfb"))
                .context("create evidence dir")?;
        }
        let receipt = args
            .supervise_receipt
            .clone()
            .unwrap_or_else(super::default_receipt_path);
        run_prepared_vm(
            prepared,
            &launch,
            Path::new(&receipt),
            args.supervise_max_cycles,
            control,
        )
        .map_err(anyhow::Error::new)
        .context("vm run failed")
    })();
    let cleanup = swtpm
        .as_mut()
        .map(|process| process.shutdown(control))
        .transpose();
    // Both exact Child handles have now been reaped, on success and failure.
    drop(swtpm);
    discard_rollback(
        args.typed.helper_rollback_dir.as_deref(),
        args.typed.helper_suspend_state.as_deref(),
    );
    (result, cleanup)
}

/// Rollback mode: drop the session's copies of the disk and UEFI variables,
/// unless Windows is suspended on them. Only the two files go, then the
/// directory if nothing else is in it.
fn discard_rollback(directory: Option<&Path>, suspend_state: Option<&Path>) {
    let Some(directory) = directory else {
        return;
    };
    if suspend_state.is_some_and(Path::exists) {
        return;
    }
    for name in ["disk.raw", "vars.fd"] {
        let _ = std::fs::remove_file(directory.join(name));
    }
    let _ = std::fs::remove_dir(directory);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_rollback_sessions_copies_go_unless_windows_is_suspended_on_them() {
        let root = std::env::temp_dir().join(format!("bridgevm-rollback-{}", std::process::id()));
        let (directory, state) = (root.join("rollback"), root.join("suspend.state"));
        std::fs::create_dir_all(&directory).unwrap();
        std::fs::write(directory.join("disk.raw"), b"disk").unwrap();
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
