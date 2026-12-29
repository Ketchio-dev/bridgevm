//! Host-scan planning: changed host files become PUTs and vanished ones guest
//! deletions. A case-only rename is the same file; a refused PUT waits for its
//! retry or a host change (`share_put_outcome`); a file the scan found but
//! could not read has not vanished; names Windows cannot keep apart are held,
//! neither uploaded nor vanished.

use super::*;

impl ShareSync {
    #[cfg(test)]
    pub fn on_host_scan<I>(&mut self, files: I) -> Vec<SyncAction>
    where
        I: IntoIterator<Item = HostFile>,
    {
        self.on_host_scan_with(files, true)
    }

    pub fn on_host_scan_normalized<I>(&mut self, files: I) -> Vec<SyncAction>
    where
        I: IntoIterator<Item = HostFile>,
    {
        self.on_host_scan_with(files, false)
    }

    fn on_host_scan_with<I>(&mut self, files: I, normalize_names: bool) -> Vec<SyncAction>
    where
        I: IntoIterator<Item = HostFile>,
    {
        let mut actions = Vec::new();
        self.host_files_scratch.clear();

        for file in files {
            let HostFile {
                name,
                size,
                mtime_ms,
            } = file;
            let name = if normalize_names {
                normalize_rel(&name)
            } else {
                name
            };
            if name.is_empty() {
                continue;
            }
            self.host_files_scratch
                .insert(name, HostFileStat { size, mtime_ms });
        }
        // A Mac file changed since its guest edit was preferred wins again (share_synced.rs),
        // also over a fetched copy whose publish failed and waits for a retry: it is sent below.
        // One deleted since keeps the guard: the guest's edit wins over the deletion, unless the
        // Mac file comes back changed before it is published.
        let host = &self.host_files_scratch;
        let changed: Vec<String> = (self.guest_changed.iter())
            .filter(|(name, stat)| host.get(*name).is_some_and(|now| now != *stat))
            .map(|(name, _)| name.clone())
            .collect();
        self.pass_changed |= !changed.is_empty();
        for name in changed {
            self.on_host_copy_kept(&name);
        }
        self.hold_windows_aliases(&mut actions);

        for (name, file) in &self.host_files_scratch {
            if self.guest_unseen_covers(name)
                || self.records.get(name).is_some_and(|record| record.host_write_failed)
                || self.guest_copy_preferred(name)
            {
                continue;
            }
            // An unconfirmed PUT is re-sent even if the host stat is the synced one.
            if self.records.get(name).is_none_or(|record| {
                record.size != file.size
                    || record.host_mtime_ms != Some(file.mtime_ms)
                    || record.put_unconfirmed
            }) {
                self.pending_host_changed.insert(name.clone());
                // A PUT the guest refused is retried after its wait or once the host file changes.
                let refused = self.put_rejected.get(name);
                if refused.is_none_or(|refused| refused.due || refused.stat != *file) {
                    actions.push(SyncAction::Get { name: name.clone() });
                }
            }
        }
        self.retain_put_rejected();
        self.new_puts.retain(|name| self.host_files_scratch.contains_key(name) || self.put_rejected.contains_key(name));

        if self.to_windows_only {
            // Deleting a Mac source leaves the Windows copy where it is.
            self.records.retain(|name, _| self.host_files_scratch.contains_key(name));
            self.end_pass(&actions, false);
            return actions;
        }
        let mut flagged = false;
        for (name, record) in &self.records {
            flagged |= record.flagged();
            if self.host_files_scratch.contains_key(name) || self.host_held(name) {
                continue;
            }
            if record.host_write_failed {
                continue;
            }
            if self.pending_guest_mtime.contains_key(name) {
                continue;
            }
            actions.push(SyncAction::DeleteGuest { name: name.clone() });
        }
        self.end_pass(&actions, flagged);

        actions
    }

    pub fn on_host_file(
        &mut self,
        name: String,
        bytes: Vec<u8>,
        mtime_ms: u128,
    ) -> Option<PushGuest> {
        let name = normalize_rel(&name);
        if self.guest_unseen_covers(&name)
            || self.records.get(&name).is_some_and(|record| record.host_write_failed)
            || self.guest_copy_preferred(&name)
        {
            return None;
        }
        self.pending_host_changed.remove(&name);
        let not_fetched = self.pending_guest_mtime.remove(&name).is_some();
        let hash = fnv1a64(&bytes);
        if let Some(record) = self.records.get_mut(&name) {
            if record.hash == Some(hash) && !record.put_unconfirmed {
                record.size = bytes.len() as u64;
                record.host_mtime_ms = Some(mtime_ms);
                self.note_same_bytes(name);
                return None;
            }
            // The guest truncates before writing: its copy is unknown until PUTOK.
            record.put_unconfirmed = true;
        }
        self.prepare_put(&name, not_fetched);
        Some(PushGuest { bytes, hash })
    }

    /// A large host file streams to the guest without being read first, so it has no hash
    /// to compare yet: it is sent whenever the scan found it changed (on_put_ok records it).
    pub fn on_host_push_streamed(&mut self, name: &str) -> bool {
        let name = normalize_rel(name);
        if self.guest_unseen_covers(&name)
            || self.records.get(&name).is_some_and(|record| record.host_write_failed)
            || self.guest_copy_preferred(&name)
        {
            return false;
        }
        self.pending_host_changed.remove(&name);
        let not_fetched = self.pending_guest_mtime.remove(&name).is_some();
        if let Some(record) = self.records.get_mut(&name) {
            record.put_unconfirmed = true;
        }
        self.prepare_put(&name, not_fetched);
        true
    }

    /// A listed Windows file never reached the Mac when its fetch failed (`not_fetched`) or it is
    /// over the size cap: the agent keeps it beside the Mac file.
    fn prepare_put(&mut self, name: &str, not_fetched: bool) {
        let over_cap = |entry: &GuestFileStat| entry.size > self.max_bytes;
        let keep_guest = not_fetched
            || !self.present_scratch.contains(name)
            || self.fetched_over_cap.contains_key(name)
            || self.guest_file_entries_scratch.get(name).is_some_and(over_cap);
        if keep_guest && !self.records.contains_key(name) {
            self.new_puts.insert(name.to_string());
        }
        // A failed upload may have changed the listed copy: never adopt it (share_adopt.rs).
        self.guest_file_entries_scratch.remove(name);
    }

    /// A deletion sent to Windows got no reply: its copy may be gone, which is no deletion made
    /// there. A Mac file that is back is sent again, over the synced Windows version only.
    pub fn on_guest_delete_unanswered(&mut self, name: &str) {
        let name = normalize_rel(name);
        if let Some(record) = self.records.get_mut(&name) {
            record.put_unconfirmed = true;
            self.pending_host_changed.insert(name);
        }
    }

    pub fn put_expects_absent(&self, name: &str) -> bool {
        self.new_puts.contains(name)
    }
}
