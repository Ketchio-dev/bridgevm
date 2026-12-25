//! This helper generation's TPM, started before the VM exists.

use crate::probe_config::ProbeConfig;
use bridgevm_hvf::tpm_tis::{LibTpms, StateKey, Tpm2Backend, TpmBackendError};

/// A guest that boots gets a power-cycled TPM, and a suspended guest continues
/// with the TPM state saved at the suspend. The state key comes over standard
/// input. On failure the caller exits before creating the VM, so no vCPU runs.
pub(super) fn generation_tpm(
    config: &ProbeConfig,
) -> Result<Option<Box<dyn Tpm2Backend>>, TpmBackendError> {
    let Some(directory) = config.tpm_state_dir.clone() else {
        return Ok(None);
    };
    let key = config
        .tpm_key_stdin
        .then(|| StateKey::read(std::io::stdin().lock()))
        .transpose()?;
    let resuming = config.suspended().is_some();
    let tpm = LibTpms::start(directory, key, resuming)?;
    println!(
        "TPM2 TIS backend: libtpms, {}",
        if resuming {
            "continuing with the state saved at the suspend"
        } else {
            "power-cycled before boot"
        }
    );
    Ok(Some(Box::new(tpm)))
}
