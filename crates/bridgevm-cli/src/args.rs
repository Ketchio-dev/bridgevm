//! Command-line arguments: the top-level commands and the own-HVF reports the
//! installed-boot wrapper runs. The native app commands are in `app.rs`.

use crate::*;

mod app;
pub(crate) use app::*;

#[derive(Debug, Parser)]
#[command(
    name = "bridgevm",
    about = "BridgeVM CLI for the native app library and local HVF tools",
    after_help = "Native app inventory (no app window or guest launch):
  bridgevm app list --json
  bridgevm app inspect VM_ID

Own-HVF reports (no guest launch):
  bridgevm hvf virtio-gpu-trace-report --trace PATH

Use COMMAND --help for details."
)]
pub(crate) struct Cli {
    #[command(subcommand)]
    pub(crate) command: Command,
}

#[derive(Debug, Subcommand)]
pub(crate) enum Command {
    /// Create and manage the VMs in your BridgeVM library.
    App(AppArgs),
    #[command(
        subcommand,
        about = "Own-HVF local-only GPU reports",
        long_about = "Own-HVF local-only GPU reports.

These commands read trace and log files and run the synthetic 3D host preflight; they do not create a VM or manage native app VM registrations."
    )]
    Hvf(HvfCommand),
}

#[derive(Debug, Subcommand)]
pub(crate) enum HvfCommand {
    /// Exercise the synthetic virtio-gpu 3D host-visible blob map/submit/fence path.
    #[command(
        name = "virtio-gpu-3d-host-preflight",
        alias = "virtio-gpu3d-host-preflight"
    )]
    VirtioGpu3dHostPreflight,
    /// Summarize a BridgeVM HVF virtio-gpu JSONL trace and optionally enforce the P3 gate.
    VirtioGpuTraceReport(HvfVirtioGpuTraceReportArgs),
}

#[derive(Debug, Parser)]
pub(crate) struct HvfVirtioGpuTraceReportArgs {
    #[arg(long, value_name = "PATH")]
    pub(crate) trace: PathBuf,
    #[arg(long, value_enum, default_value_t = VirtioGpuTraceProtocolChoice::Auto)]
    pub(crate) protocol: VirtioGpuTraceProtocolChoice,
    #[arg(long)]
    pub(crate) require_p3_gate: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, ValueEnum)]
pub(crate) enum VirtioGpuTraceProtocolChoice {
    Auto,
    Venus,
}

impl VirtioGpuTraceProtocolChoice {
    pub(crate) fn label(self) -> &'static str {
        match self {
            Self::Auto => "auto",
            Self::Venus => "venus",
        }
    }
}

#[cfg(test)]
mod tests;
