//! Additional Mac folders are copy sources only. A single request queue serves the
//! folders in turn. Never change the meaning of a relative name on that queue.

use super::*;
use bridgevm_hvf::snapshot_pair::{write_file_atomically, COPY_VERSIONS_SUFFIX};

#[derive(serde::Serialize, serde::Deserialize)]
struct CopyVersions {
    host: PathBuf,
    guest: String,
    files: std::collections::HashMap<String, share_sync::share_synced::SyncedFile>,
    marks: HashSet<String>,
}

fn versions_path(vars: &Path) -> PathBuf {
    let mut path = vars.as_os_str().to_owned();
    path.push(COPY_VERSIONS_SUFFIX);
    path.into()
}

/// Key by the pair of folders, never the position in the menu. Consume the
/// file once. After a crash unknown Windows versions get kept as siblings.
pub(in crate::agent_console) fn load_copy_versions(
    vars: &Path,
    folders: &mut VecDeque<ShareState>,
) {
    let path = versions_path(vars);
    let Ok(data) = std::fs::read(&path) else {
        return;
    };
    if std::fs::remove_file(&path).is_err() {
        return;
    }
    let Ok(saved) = serde_json::from_slice::<Vec<CopyVersions>>(&data) else {
        return;
    };
    for copy in saved {
        if let Some(share) = folders
            .iter_mut()
            .find(|s| s.host_dir == copy.host && s.guest_dir == copy.guest)
        {
            share.engine.load_synced(copy.files, copy.marks);
        }
    }
}

fn mac_root(path: &Path) -> PathBuf {
    // A disconnected copy can be missing below a symlink (including /var).
    // Compare it with existing roots in the same namespace even before it returns.
    let resolved = path
        .ancestors()
        .find_map(|parent| {
            let base = parent.canonicalize().ok()?;
            Some(base.join(path.strip_prefix(parent).ok()?))
        })
        .unwrap_or_else(|| path.to_path_buf());
    share_sync::composed(&resolved.to_string_lossy())
        .to_lowercase()
        .into()
}

fn windows_root(path: &str) -> Option<PathBuf> {
    let path = path.replace('\\', "/");
    let (drive, tail) = path.split_once(":/")?;
    if drive.len() != 1 || !drive.as_bytes()[0].is_ascii_alphabetic() {
        return None;
    }
    let mut root = PathBuf::from(drive.to_ascii_lowercase());
    for part in tail.split('/').filter(|s| !s.is_empty()) {
        if part.ends_with([' ', '.']) || part.contains([':', '~']) {
            return None;
        }
        root.push(share_sync::composed(part).to_lowercase());
    }
    Some(root)
}

pub(in crate::agent_console) fn copy_folders(
    main: &ShareState,
    pairs: &str,
    resumed: bool,
) -> VecDeque<ShareState> {
    let mut folders = VecDeque::new();
    let Ok(paths) = serde_json::from_str::<Vec<[String; 2]>>(pairs) else {
        println!("BVAGENT COPYFOLDER 0 invalid");
        return folders;
    };
    let mut roots = vec![(mac_root(&main.host_dir), windows_root(&main.guest_dir))];
    for (index, [source, guest]) in paths.into_iter().enumerate() {
        let number = index + 1;
        let path = PathBuf::from(source);
        let host = mac_root(&path);
        // macOS can decompose launch arguments. Restore the generated
        // Windows name from Settings. NTFS treats the two spellings as distinct.
        let guest = share_sync::composed(&guest).into_owned();
        let win = windows_root(&guest);
        let separate = win.as_ref().is_some_and(|dest| {
            dest.parent() == Some(Path::new("c/bridgevm copies"))
                && roots.iter().all(|(mac, windows)| {
                    !host.starts_with(mac)
                        && !mac.starts_with(&host)
                        && windows
                            .as_ref()
                            .is_some_and(|root| !dest.starts_with(root) && !root.starts_with(dest))
                })
        });
        if !path.is_absolute() || !separate || guest.chars().any(char::is_control) {
            println!("BVAGENT COPYFOLDER {number} invalid");
            continue;
        }
        roots.push((host, win));
        let engine = ShareSync::to_windows(main.engine.max_bytes() / 1024, resumed);
        let mut share = ShareState::for_folder(engine, path, guest, main.interval, Some(number));
        share.host_watch = HostWatch::Pending;
        folders.push_back(share);
    }
    folders
}

impl ShareState {
    pub(in crate::agent_console) fn poll_due(&self, now: Instant) -> bool {
        // A walk triggered by a Mac save can yield several files. Drain
        // its plan even after that walk has consumed the notification.
        self.listing_due(now)
            || (!self.root_blocked() && !self.listing_held()
                && (!self.host_actions.is_empty() || self.mac_changed(now)))
    }

    fn listing_due(&self, now: Instant) -> bool {
        let interval = if self.guest_changed && !self.root_blocked() && !self.listing_held() {
            // A full listing of a busy tree can occupy the guest for
            // hundreds of milliseconds. Space extra listings by their
            // measured cost without delaying the normal poll.
            self.interval.min(CHANGE_DEBOUNCE.max(self.last_listing_cost.saturating_mul(16)))
        } else {
            self.interval
        };
        self.last_poll.is_none_or(|at| now.duration_since(at) >= interval)
    }
}

impl AgentConsoleHarness {
    pub(in crate::agent_console) fn save_copy_versions(
        &mut self,
        vars: &Path,
        powered_off: bool,
    ) -> std::io::Result<()> {
        let mut saved = Vec::new();
        for folder in self
            .share
            .iter_mut()
            .chain(&mut self.waiting_shares)
            .filter(|s| s.copy_number.is_some())
        {
            let (files, marks) = folder.engine.take_copy_versions(powered_off);
            saved.push(CopyVersions {
                host: folder.host_dir.clone(),
                guest: folder.guest_dir.clone(),
                files,
                marks,
            });
        }
        write_file_atomically(&versions_path(vars), &serde_json::to_vec(&saved)?)
    }

    pub(in crate::agent_console) fn select_due_share(&mut self, now: Instant) {
        if self.waiting_shares.is_empty()
            || self
                .share
                .as_ref()
                .is_some_and(|s| s.held_put.is_some() || s.last_poll.is_none())
        {
            return;
        }
        if let Some(next) = self.waiting_shares.iter().position(|s| s.poll_due(now)) {
            let share = self.waiting_shares.remove(next).unwrap();
            if let Some(last) = self.share.replace(share) {
                self.waiting_shares.push_back(last);
            }
        }
    }

    pub(in crate::agent_console) fn request_share_listing(&mut self, now: Instant) {
        let Some(share) = self.share.as_mut() else {
            return;
        };
        // A Mac notification never reschedules the periodic Windows poll.
        if !share.listing_due(now) {
            return;
        }
        // The initial listing lets Explorer open the Windows folder. Then
        // let other folders through while the source is unplugged or idle.
        if share.copy_number.is_some()
            && share.last_poll.is_some()
            && (share.root_blocked()
                || (!share.listing_held()
                    && share.engine.applied_listing()
                    && share
                        .kept_host_walk(now)
                        .is_some_and(|walk| share.host_plan_unchanged(walk))))
        {
            share.last_poll = Some(now);
            return;
        }
        self.queue.push_back(ServiceReq::ShareLs);
    }
}
