//! Case-only renames. NTFS looks names up case-insensitively and Win32 drops
//! trailing dots and spaces from the last component, so a renamed name can
//! still be the same file on the other side; treat it as that file. Host names
//! that share one Windows name never get here: `share_win_alias` holds them.

use super::*;

/// Simple per-character upper-case fold (BMP only, one-to-one mappings only)
/// with trailing dots and spaces trimmed from the last component.
pub fn windows_key(name: &str) -> String {
    let fold = |c: char| {
        let mut upper = c.to_uppercase();
        match (upper.next(), upper.next()) {
            (Some(u), None) if u32::from(c) <= 0xFFFF && u32::from(u) <= 0xFFFF => u,
            _ => c,
        }
    };
    name.trim_end_matches(['.', ' ']).chars().map(fold).collect()
}

/// Windows key -> the only name with that key (None when several share it).
fn unique_by_key<'a>(names: impl Iterator<Item = &'a String>) -> HashMap<String, Option<&'a String>> {
    let mut map = HashMap::new();
    for name in names {
        map.entry(windows_key(name))
            .and_modify(|slot| *slot = None)
            .or_insert(Some(name));
    }
    map
}

/// Pairs a listed name that is not known with the known name (a record, or at
/// a session's first listing a Mac file) that `movable` allows, when each is
/// the only name with that key on its side.
fn renamed_pairs<'a, V>(
    listed: impl Iterator<Item = &'a String>,
    known: &'a HashMap<String, V>,
    movable: impl Fn(&str, &V) -> bool,
) -> Vec<(String, String)> {
    let recorded = unique_by_key(known.keys());
    let mut pairs = Vec::new();
    for (key, name) in unique_by_key(listed) {
        let Some(name) = name.filter(|name| !known.contains_key(*name)) else {
            continue;
        };
        let Some(Some(old)) = recorded.get(&key) else {
            continue;
        };
        if movable(old, &known[*old]) {
            pairs.push((name.clone(), (*old).clone()));
        }
    }
    pairs
}

impl ShareSync {
    /// The record key follows the host spelling: a host-side case rename moves
    /// the record instead of uploading a copy and deleting the guest original.
    pub(super) fn adopt_host_renames(&mut self) {
        let host = &self.host_files_scratch;
        let records = &self.records;
        if !host.keys().any(|name| !records.contains_key(name))
            || !records.keys().any(|name| !host.contains_key(name))
        {
            return;
        }
        let movable = |name: &str, record: &FileRecord| !host.contains_key(name) && !record.host_write_failed;
        for (new, old) in renamed_pairs(host.keys(), records, movable) {
            self.pass_changed = true;
            if let Some(record) = self.records.remove(&old) {
                self.records.insert(new.clone(), record);
            }
            if let Some(mtime) = self.pending_guest_mtime.remove(&old) {
                self.pending_guest_mtime.insert(new.clone(), mtime);
            }
            if self.pending_host_changed.remove(&old) {
                self.pending_host_changed.insert(new);
            }
        }
    }

    /// The last session may have synced under the old spelling, even if the Mac
    /// already renamed the file before that session stopped. Never move a
    /// version away from an unconfirmed PUT: it may have cut the file short.
    fn align_saved_spellings(&mut self) {
        let host = &self.host_files_scratch;
        if self.synced.is_empty() || !host.keys().any(|name| !self.synced.contains_key(name)) {
            return;
        }
        // A failed PUT can predate another rename, so its spelling may
        // match neither the saved history nor the current Mac name.
        let marked: HashSet<_> = self.marks.keys().map(|name| windows_key(name)).collect();
        for (new, old) in renamed_pairs(host.keys(), &self.synced, |old, _| !host.contains_key(old)) {
            if !marked.is_empty() && marked.contains(&windows_key(&new)) {
                continue;
            }
            let versions = self.synced[&old];
            self.forget_synced(&old);
            self.synced.insert(new.clone(), versions);
            self.synced_changes.insert(new, Some(versions));
        }
    }

    /// The guest keeps its own spelling: list it under the record's name, so
    /// a guest-side case rename neither deletes nor re-fetches the file. A new
    /// session has no records yet: its first listing pairs with the Mac files,
    /// so the synced state and adoption (share_synced.rs, share_adopt.rs) find
    /// a Windows edit made under the other spelling.
    pub(super) fn alias_guest_renames(&mut self) {
        if self.listings == 0 {
            self.align_saved_spellings();
        }
        let listed = &self.guest_file_entries_scratch;
        let present = &self.present_scratch;
        let records = &self.records;
        let mut pairs = Vec::new();
        if self.listings == 0 {
            let host = &self.host_files_scratch;
            pairs = renamed_pairs(listed.keys(), host, |name, _| !present.contains(name) && !records.contains_key(name));
        }
        if listed.keys().any(|name| !records.contains_key(name)) && records.keys().any(|name| !present.contains(name)) {
            let movable = |name: &str, record: &FileRecord| !present.contains(name) && !record.host_write_failed;
            pairs.extend(renamed_pairs(listed.keys(), records, movable));
        }
        for (name, known) in pairs {
            if let Some(entry) = self.guest_file_entries_scratch.remove(&name) {
                self.guest_file_entries_scratch.insert(known.clone(), entry);
                self.present_scratch.remove(&name);
                self.present_scratch.insert(known);
            }
        }
    }
}
