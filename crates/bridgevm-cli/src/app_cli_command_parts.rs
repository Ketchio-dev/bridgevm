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
