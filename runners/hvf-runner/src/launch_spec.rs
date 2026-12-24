//! `--launch-spec`: the app's launch path. Runs the VMM helper for the VM the
//! manifest names, owned by the app over stdin and stdout.

use anyhow::{bail, Context, Result};
use bridgevm_hvf_runtime::{prepare, LaunchManifest};
use std::path::Path;

#[path = "cancellation_signals.rs"]
mod signals;
#[path = "launch_spec_args.rs"]
mod spec_args;
pub(crate) use spec_args::LaunchSpecArgs;
#[path = "launch_spec_execution.rs"]
mod execution;
#[path = "launch_spec_options.rs"]
mod options;
#[path = "owned_protocol_run.rs"]
mod protocol;

pub(crate) fn run_launch_spec(spec: &str, args: &crate::Args) -> Result<()> {
    let text =
        std::fs::read_to_string(spec).with_context(|| format!("read launch manifest {spec}"))?;
    let manifest = match LaunchManifest::parse(&text) {
        Ok(manifest) => manifest,
        Err(error) => bail!("launch manifest rejected: {error}"),
    };
    if let Some(helper) = &args.typed.helper {
        return protocol::run(manifest, &text, args, helper);
    }
    if let Err(error) = prepare(manifest, "hvf-runner --launch-spec") {
        bail!("launch refused: {error}");
    }
    println!("launch manifest accepted: images can be leased");
    Ok(())
}

/// The repo firmware in a checkout; the app bundle passes --helper-firmware.
fn default_firmware_code() -> std::path::PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../crates/bridgevm-hvf/firmware/edk2-aarch64-secure-code.fd")
}
