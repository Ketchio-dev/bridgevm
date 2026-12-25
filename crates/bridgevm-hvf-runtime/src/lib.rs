//! Product runtime over `bridgevm-hvf`.
//!
//! The app starts `hvf-runner` with a JSON manifest naming the disk, the UEFI
//! variables and the sizing. This crate leases both files for writing, runs
//! the VMM helper without a shell, starts it again when Windows restarts, and
//! owns the helper's and swtpm's processes until they are reaped. Device
//! models stay in `bridgevm-hvf`; signal policy stays in the runner.

mod error;
mod manifest;
mod owned_child;
mod run;
#[cfg(test)]
mod test_support;
mod vm_builder;
mod vm_process;
mod vtpm;

pub use error::RuntimeError;
pub use manifest::LaunchManifest;
pub use run::{run_prepared_vm, HelperEvent};
pub use vm_builder::{prepare, PreparedVm};
pub use vm_process::{
    helper_env, spawn_helper, AgentUpdateSurface, DeviceSurfaces, GpuSurface, HelperLaunch,
    ShareSurface, VenusStack,
};
pub use vtpm::{start_swtpm, SwtpmProcess, VtpmConfig};

/// A line for the app's log. The app can be gone, and `eprintln!` would then panic, which skips
/// Windows' shutdown and the final disk sync.
pub fn report(line: impl std::fmt::Display) {
    use std::io::Write;
    let _ = writeln!(std::io::stderr(), "{line}");
}
