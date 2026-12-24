//! Hands `bridgevm app` commands to the installed app's own CLI, without a shell.

use crate::*;
use std::ffi::OsString;
use std::os::unix::process::CommandExt;

mod doctor;
mod resolver;
#[cfg(test)]
mod tests;

pub(crate) fn run(args: AppArgs) -> Result<()> {
    if matches!(args.command, AppCommand::Doctor) {
        return doctor::run(args.json, args.library.as_deref());
    }
    let executable = resolver::resolve()?;
    let error = ProcessCommand::new(&executable)
        .args(native_arguments(args))
        .exec();
    Err(error)
        .with_context(|| format!("could not execute native app CLI: {}", executable.display()))
}

fn native_arguments(args: AppArgs) -> Vec<OsString> {
    let mut native = vec!["--cli".into()];
    native.extend(args.command.into_native());
    if let Some(library) = args.library {
        native.extend(["--library".into(), library.into()]);
    }
    if args.json {
        native.push("--json".into());
    }
    native
}

impl AppCommand {
    fn into_native(self) -> Vec<OsString> {
        let set = |verb: &str, id: String, flag: &str, value: String| {
            vec![verb.into(), id.into(), flag.into(), value.into()]
        };
        let (verb, id) = match self {
            Self::Doctor => unreachable!("doctor runs here, not in the app"),
            Self::List => return vec!["list".into()],
            Self::CreateWindows(args) => return args.into_native(),
            Self::SnapshotExport { id, output } => {
                return vec!["snapshot-export".into(), id.into(), output.into()]
            }
            Self::SetNetwork { id, network } => {
                return set("set-network", id, "--network", network)
            }
            Self::SetDurableDiskWrites {
                id,
                durable_disk_writes,
            } => {
                return set(
                    "set-durable-disk-writes",
                    id,
                    "--durable-disk-writes",
                    durable_disk_writes,
                )
            }
            Self::SetAutoStart { id, auto_start } => {
                return set("set-auto-start", id, "--auto-start", auto_start)
            }
            Self::SetResolution { id, resolution } => {
                return set("set-resolution", id, "--resolution", resolution)
            }
            Self::SetRetina { id, retina } => return set("set-retina", id, "--retina", retina),
            Self::SetHardwareCursor {
                id,
                hardware_cursor,
            } => {
                return set(
                    "set-hardware-cursor",
                    id,
                    "--hardware-cursor",
                    hardware_cursor,
                )
            }
            Self::SetCommandKey { id, command_key } => {
                return set("set-command-key", id, "--command-key", command_key)
            }
            Self::SetResources {
                id,
                cpus,
                memory_mib,
            } => {
                let mut native = set("set-resources", id, "--cpus", cpus.to_string());
                native.extend(["--memory-mib".into(), memory_mib.to_string().into()]);
                return native;
            }
            Self::Inspect { id } => ("inspect", id),
            Self::Settings { id } => ("settings", id),
            Self::SnapshotList { id } => ("snapshot-list", id),
            Self::Readiness { id } => ("readiness", id),
            Self::Status { id } => ("status", id),
            Self::Start { id } => ("start", id),
            Self::Pause { id } => ("pause", id),
            Self::Resume { id } => ("resume", id),
            Self::Suspend { id } => ("suspend", id),
            Self::Stop { id } => ("stop", id),
            Self::Install { id } => ("install", id),
            Self::InstallStatus { id } => ("install-status", id),
            Self::InstallCancel { id } => ("install-cancel", id),
            Self::SnapshotCreate { id } => ("snapshot-create", id),
            Self::SnapshotRestore { id } => ("snapshot-restore", id),
        };
        vec![verb.into(), id.into()]
    }
}

impl AppCreateWindowsArgs {
    fn into_native(self) -> Vec<OsString> {
        let mut native: Vec<OsString> = vec![
            "create-windows".into(),
            self.name.into(),
            "--iso".into(),
            self.iso.into(),
            "--disk-gib".into(),
            self.disk_gib.to_string().into(),
            "--cpus".into(),
            self.cpus.to_string().into(),
            "--resolution".into(),
            self.resolution.into(),
        ];
        // Without --memory-mib the app picks the size for this Mac, as its Create sheet does.
        if let Some(memory_mib) = self.memory_mib {
            native.extend(["--memory-mib".into(), memory_mib.to_string().into()]);
        }
        if self.no_network {
            native.push("--no-network".into());
        }
        if self.fetch_drivers {
            native.push("--fetch-drivers".into());
        }
        native
    }
}
