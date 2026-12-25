//! Runs the helper for one VM.
use anyhow::{Context, Result};
use bridgevm_hvf_runtime::{run_prepared_vm, PreparedVm, RunTermination, RuntimeControl};
use std::path::Path;
pub(crate) fn execute(
    prepared: &PreparedVm,
    args: &crate::Args,
    helper: &Path,
    state_key: Option<Vec<u8>>,
    control: &RuntimeControl<'_>,
) -> Result<RunTermination> {
    let launch = super::options::build(args, helper, state_key);
    let rollback = args.typed.helper_rollback_dir.as_deref();
    let suspend_state = args.typed.helper_suspend_state.as_deref();
    // What a killed session left; a suspended one continues on its copies.
    discard_rollback(rollback, suspend_state);
    if let Some(surfaces) = &launch.surfaces {
        std::fs::create_dir_all(surfaces.evidence_dir.join("ramfb"))
            .context("create evidence dir")?;
    }
    // The exact Child handle has been reaped when this returns, on success and failure.
    let result = run_prepared_vm(prepared, &launch, control)
        .map_err(anyhow::Error::new)
        .context("vm run failed");
    discard_rollback(rollback, suspend_state);
    result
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
