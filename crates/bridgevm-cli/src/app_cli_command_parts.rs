use super::*;

#[rustfmt::skip]
impl AppCommand {
    pub(super) fn into_native_arguments(self) -> Vec<OsString> {
        let (verb, id) = match self {
            Self::Doctor => unreachable!("app doctor is handled before native command forwarding"), Self::CreateWindows(args) => return args.into_native_arguments(), Self::SnapshotExport(args) => return args.into_native_arguments(), Self::Query(query) => query.into_parts(),
            Self::SetNetwork { id, network } => {
                let mut args = super::create_arguments::native_id_arguments("set-network", Some(id));
                args.extend(["--network".into(), network.into()]);
                return args;
            }
            Self::SetDurableDiskWrites { id, durable_disk_writes } => {
                let mut args = super::create_arguments::native_id_arguments("set-durable-disk-writes", Some(id));
                args.extend(["--durable-disk-writes".into(), durable_disk_writes.into()]);
                return args;
            }
            Self::SetAutoStart { id, auto_start } => {
                let mut args = super::create_arguments::native_id_arguments("set-auto-start", Some(id));
                args.extend(["--auto-start".into(), auto_start.into()]);
                return args;
            }
            Self::SetResolution { id, resolution } => {
                let mut args = super::create_arguments::native_id_arguments("set-resolution", Some(id));
                args.extend(["--resolution".into(), resolution.into()]);
                return args;
            }
            Self::SetRetina { id, retina } => {
                let mut args = super::create_arguments::native_id_arguments("set-retina", Some(id));
                args.extend(["--retina".into(), retina.into()]);
                return args;
            }
            Self::SetHardwareCursor { id, hardware_cursor } => {
                let mut args = super::create_arguments::native_id_arguments("set-hardware-cursor", Some(id));
                args.extend(["--hardware-cursor".into(), hardware_cursor.into()]);
                return args;
            }
            Self::SetCommandKey { id, command_key } => {
                let mut args = super::create_arguments::native_id_arguments("set-command-key", Some(id));
                args.extend(["--command-key".into(), command_key.into()]);
                return args;
            }
            Self::SetResources { id, cpus, memory_mib } => {
                let mut args = super::create_arguments::native_id_arguments("set-resources", Some(id));
                args.extend(["--cpus".into(), cpus.to_string().into(), "--memory-mib".into(), memory_mib.to_string().into()]);
                return args;
            }
            Self::Start { id } => ("start", Some(id)), Self::Stop { id } => ("stop", Some(id)),
            Self::Pause { id } => ("pause", Some(id)), Self::Resume { id } => ("resume", Some(id)),
            Self::Suspend { id } => ("suspend", Some(id)),
            Self::Install { id } => ("install", Some(id)), Self::InstallStatus { id } => ("install-status", Some(id)),
            Self::InstallCancel { id } => ("install-cancel", Some(id)), Self::SnapshotCreate { id } => ("snapshot-create", Some(id)), Self::SnapshotRestore { id } => ("snapshot-restore", Some(id)),
        };
        super::create_arguments::native_id_arguments(verb, id)
    }
}
