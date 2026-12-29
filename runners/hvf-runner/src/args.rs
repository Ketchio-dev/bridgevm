//! Command-line arguments and dispatch for hvf-runner.

use anyhow::Result;
use clap::Parser;
use std::path::PathBuf;

#[cfg(not(debug_assertions))]
#[path = "release_exec_policy.rs"]
mod release_exec_policy;

#[derive(Debug, Parser)]
#[command(
    name = "hvf-runner",
    about = "BridgeVM Apple Hypervisor.framework runner"
)]
pub(crate) struct Args {
    #[arg(long)]
    pub(crate) watchdog_ms: Option<u64>,
    #[arg(long)]
    pub(crate) agent_clipboard_sync: bool,
    #[arg(long, value_name = "DIR")]
    pub(crate) agent_share_host: Option<PathBuf>,
    /// Copy Mac files into Windows without writing back into this folder.
    #[arg(long, value_name = "DIR", conflicts_with = "agent_share_host")]
    pub(crate) agent_share_to_windows: Option<PathBuf>,
    #[arg(long, value_name = "DIR")]
    pub(crate) agent_share_guest: Option<String>,
    /// Extra Mac folders are sources only. Each has its own non-overlapping Windows destination.
    #[arg(long, num_args = 2, value_names = ["MAC_DIR", "WINDOWS_DIR"])]
    pub(crate) agent_copy_folder: Vec<String>,
    #[arg(long)]
    pub(crate) agent_share_ms: Option<u64>,
    #[arg(long)]
    pub(crate) agent_share_max_kb: Option<u64>,
    #[arg(long)]
    pub(crate) virtio_net: bool,
    /// An inbound TCP port forward of the NAT, `HOST:GUEST` (host 127.0.0.1
    /// only); repeatable (`BRIDGEVM_NET_FORWARD`).
    #[arg(long = "net-forward", value_name = "HOST:GUEST", value_parser = parse_net_forward)]
    pub(crate) net_forwards: Vec<(u16, u16)>,
    #[arg(long)]
    pub(crate) nvme_buffered_io: bool,
    /// The user's opt-in: every guest flush waits for F_FULLFSYNC (`BRIDGEVM_NVME_FLUSH=durable`).
    #[arg(long)]
    pub(crate) nvme_durable_flush: bool,
    /// The user's Windows display resolution, `WxH` (`BRIDGEVM_GUEST_RESOLUTION`).
    #[arg(long, value_name = "WxH", value_parser = clap::builder::NonEmptyStringValueParser::new())]
    pub(crate) guest_resolution: Option<String>,
    /// The 2D virtio-gpu display device for a guest with the signed virtio-win
    /// display driver (`BRIDGEVM_VIRTIO_GPU=1`); `--virtio-gpu-3d` wins.
    #[arg(long)]
    pub(crate) virtio_gpu: bool,
    #[arg(long)]
    pub(crate) virtio_gpu_3d: bool,
    #[arg(long)]
    pub(crate) virtio_gpu_device_id: Option<String>,
    #[command(flatten)]
    pub(crate) typed: crate::launch_spec::LaunchSpecArgs,
}

pub(crate) fn run() -> Result<()> {
    let args = Args::parse();

    #[cfg(not(debug_assertions))]
    release_exec_policy::validate(&args)?;

    if let Some(spec) = &args.typed.launch_spec {
        return crate::launch_spec::run_launch_spec(spec, &args);
    }

    println!("hvf-runner: pass --launch-spec <spec.json> (the app's launch path)");
    Ok(())
}

fn parse_net_forward(value: &str) -> Result<(u16, u16), String> {
    let ports = value.split_once(':').and_then(|(host, guest)| {
        Some((
            host.parse().ok()?,
            guest.parse().ok().filter(|&port: &u16| port != 0)?,
        ))
    });
    ports.ok_or_else(|| format!("'{value}' is not HOST:GUEST port numbers"))
}
