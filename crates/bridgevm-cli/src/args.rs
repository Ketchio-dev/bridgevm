//! Command-line arguments: the top-level commands and the own-HVF reports the
//! installed-boot wrapper runs.

use crate::*;
use std::ffi::OsString;

#[derive(Debug, Parser)]
#[command(
    name = "bridgevm",
    about = "BridgeVM CLI for the native app library and local HVF tools",
    after_help = "Start with `bridgevm app --help`."
)]
pub(crate) struct Cli {
    #[command(subcommand)]
    pub(crate) command: Command,
}

#[derive(Debug, Subcommand)]
pub(crate) enum Command {
    /// Create and manage the VMs in your BridgeVM library, through the installed app.
    #[command(disable_help_flag = true)]
    App {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        arguments: Vec<OsString>,
    },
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
