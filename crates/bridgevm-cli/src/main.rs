//! The `bridgevm` command-line front-end.
//!
//! Forwards native app commands to the packaged app CLI and runs the local
//! own-HVF report commands.

use anyhow::{bail, Context, Result};
use clap::{Parser, Subcommand, ValueEnum};
use std::{
    env,
    fs::{self, OpenOptions},
    io::{BufRead, BufReader, Read},
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    process::Command as ProcessCommand,
};

mod app_cli;
mod args;
mod virtio_gpu_trace;

use args::*;

fn main() -> Result<()> {
    match Cli::parse().command {
        Command::App { arguments } => app_cli::run(arguments),
        Command::Hvf(HvfCommand::VirtioGpu3dHostPreflight) => {
            print!(
                "{}",
                bridgevm_hvf::probe_virtio_gpu_3d_host_preflight().render_text()
            );
            Ok(())
        }
        Command::Hvf(HvfCommand::VirtioGpuTraceReport(args)) => virtio_gpu_trace::run(&args),
    }
}
