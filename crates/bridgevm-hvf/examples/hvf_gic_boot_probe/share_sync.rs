use std::collections::{HashMap, HashSet};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LsEntry {
    pub name: String,
    pub size: u64,
    pub is_dir: bool,
    pub mtime: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HostFile {
    pub name: String,
    pub size: u64,
    pub mtime_ms: u128,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SyncAction {
    Get { name: String },
    DeleteGuest { name: String },
    DeleteHost { name: String },
    Skip { name: String, reason: SkipReason },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SkipReason {
    /// Over `limit`, the size cap.
    TooLarge { size: u64, limit: u64 },
    WindowsAlias(Vec<String>),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum GuestFileOutcome {
    AlreadySynced,
    WriteHost(Vec<u8>),
    Skip(SkipReason),
}

/// `on_guest_version`'s answer: the bytes stay with the caller.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum GuestVersion {
    AlreadySynced,
    WriteHost,
    Skip(SkipReason),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PushGuest {
    pub bytes: Vec<u8>,
    pub hash: u64,
}

/// The Mac version a guest edit may replace. Restart preferences and large
/// files adopted without a read have only the scan's size and time.
#[derive(Debug, Clone, Copy)]
pub struct MacVersion {
    pub stat: (u64, u128),
    pub hash: Option<u64>,
}

impl From<(u64, u128)> for MacVersion {
    fn from(stat: (u64, u128)) -> Self {
        Self { stat, hash: None }
    }
}

#[derive(Debug, Clone, PartialEq)]
struct FileRecord {
    size: u64,
    /// None for a large file recorded from its size and time alone (share_adopt.rs).
    hash: Option<u64>,
    host_mtime_ms: Option<u128>,
    guest_mtime: Option<String>,
    awaiting_guest_stamp: bool,
    host_write_failed: bool,
    put_unconfirmed: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct HostFileStat {
    size: u64,
    mtime_ms: u128,
}

#[derive(Debug, Clone, PartialEq)]
struct GuestFileStat {
    size: u64,
    mtime: String,
}

/// Clone and PartialEq for the debug check of a skipped pass (share_sync_idle.rs).
#[derive(Default, Clone, PartialEq)]
pub struct ShareSync {
    /// Mac files are copied to Windows, without importing edits or propagating deletions.
    to_windows_only: bool,
    resumed: bool,
    records: HashMap<String, FileRecord>,
    max_bytes: u64,
    guest_skip_seen: HashSet<(String, String, SkipKey)>,
    pending_guest_mtime: HashMap<String, String>,
    pending_host_changed: HashSet<String>,
    present_scratch: HashSet<String>,
    guest_file_entries_scratch: HashMap<String, GuestFileStat>,
    host_files_scratch: HashMap<String, HostFileStat>,
    put_rejected: HashMap<String, share_put_outcome::RefusedPut>,
    /// Names whose PUT may replace no Windows file: absent from Windows at their first PUT (a retry
    /// may see them listed), or listed with a version the Mac never had (share_synced.rs,
    /// share_sync_host.rs prepare_put).
    new_puts: HashSet<String>,
    host_unseen: HashSet<String>,
    /// Directory rows with size 1: the guest listed but did not enter a reparse point.
    guest_unseen: HashSet<String>,
    host_aliased: HashSet<String>,
    refused_names_seen: (usize, u64),
    fetched_over_cap: HashMap<String, String>,
    refused_writes: share_write_failures::RefusedWrites,
    /// The Windows folder was missing or the agent restarted: the next listing may be of another one.
    guest_root_lost: bool,
    /// This session has had a guest listing reply, even a refused one (share_adopt.rs).
    listed: bool,
    /// Guest listings applied this session; only the first one is adopted from.
    listings: u32,
    /// The Mac folder is not there (its drive is unplugged): a listing has no Mac files to be
    /// compared with, so it neither plans anything nor counts as this session's first.
    host_away: bool,
    /// The next first listing follows such an absence (keep_unsynced_guest_copies).
    host_was_away: bool,
    /// Synced versions and unconfirmed PUTs across sessions (share_synced.rs).
    synced: HashMap<String, share_synced::SyncedFile>,
    /// Marked names: an unconfirmed PUT or a loaded mark (None), or a settling copy (until when).
    marks: HashMap<String, Option<std::time::Instant>>,
    synced_changes: HashMap<String, Option<share_synced::SyncedFile>>,
    synced_dirty: bool,
    /// Guest edits preferred at the first listing, with the Mac file's stat then.
    guest_changed: HashMap<String, HostFileStat>,
    /// A prior share run lacked observed guest power-off. Sharing-off crashes remain unknown.
    previous_unclean: bool,
    // Only the version from the first listing, retained through retries of that version.
    recovery_copies: HashMap<String, GuestFileStat>,
    /// Recovery's original must stay protected across clean stop until its reverse PUT confirms.
    recovery_puts: HashSet<String>,
    /// Names with a PUT held, queued or in flight, as the service holds them at each listing.
    puts_under_way: HashSet<String>,
    /// A pass, or the setup before it, changed what a later pass reads (share_sync_idle.rs).
    pass_changed: bool,
    /// The last pass was idle: run again on the same input it would plan and change nothing.
    idle: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
enum SkipKey {
    TooLarge,
}

impl ShareSync {
    pub fn new(max_kb: u64) -> Self {
        Self {
            max_bytes: max_kb.saturating_mul(1024),
            ..Self::default()
        }
    }

    pub fn to_windows(max_kb: u64, resumed: bool) -> Self {
        Self { to_windows_only: true, resumed, ..Self::new(max_kb) }
    }

    pub fn to_windows_only(&self) -> bool { self.to_windows_only }

    /// The share's size cap.
    pub fn max_bytes(&self) -> u64 {
        self.max_bytes
    }

    pub fn set_previous_unclean(&mut self, unclean: bool) { self.previous_unclean = unclean; }
    pub fn recovery_copy(&self, name: &str) -> bool { self.recovery_copies.contains_key(name) }
    pub fn recovery_pending(&self) -> bool { !self.recovery_puts.is_empty() }

    pub fn note_guest_root_lost(&mut self) {
        if self.to_windows_only {
            self.listed = false;
            self.listings = 0;
        }
        self.guest_root_lost = true;
        self.pass_changed = true;
    }

    /// The Mac folder is away. Files that have not synced this session wait for a listing made
    /// after it is back, as at a start: until then an edit on either side cannot be told.
    pub fn note_host_away(&mut self) {
        self.host_away = true;
        self.host_was_away = true;
        self.listed = false;
        self.listings = 0;
        self.pass_changed = true;
    }

    /// The Mac folder was scanned.
    pub fn note_host_back(&mut self) {
        self.host_away = false;
    }

    /// The names that have synced this session.
    pub fn synced_names(&self) -> HashSet<String> {
        self.records.keys().cloned().collect()
    }

    /// After an unplugged drive came back: `waiting` are synced names not yet looked for on it,
    /// `files` this scan's. A file the drive lacks is not a deletion, and one older than the synced
    /// version (a lost last write) is not an edit. Both are forgotten, and returned: a missing one is
    /// fetched again, an older one is sent with Windows' file, if any, kept beside it. Names below
    /// one that cannot be read go on waiting; any other is deleted and edited as ever from here on.
    pub fn settle_returned_files(&mut self, waiting: &mut HashSet<String>, files: &[HostFile]) -> Vec<String> {
        let older = |sync: &Self, name: &str, mtime_ms: u128| {
            (sync.records.get(name).and_then(|record| record.host_mtime_ms)).is_some_and(|synced| synced > mtime_ms)
        };
        let mut lost: Vec<String> = (files.iter())
            .filter(|file| waiting.remove(&file.name) && older(self, &file.name, file.mtime_ms))
            .map(|file| file.name.clone())
            .collect();
        let absent: Vec<String> = waiting.iter().filter(|name| !self.host_unseen_covers(name)).cloned().collect();
        if !absent.is_empty() {
            // Under another spelling (a case-only rename) it is there.
            let spelled: HashMap<String, u128> =
                files.iter().map(|file| (share_host_unseen::unseen_key(&file.name), file.mtime_ms)).collect();
            for name in absent {
                waiting.remove(&name);
                let there = spelled.get(&share_host_unseen::unseen_key(&name));
                if there.is_none_or(|mtime_ms| older(self, &name, *mtime_ms)) {
                    lost.push(name);
                }
            }
        }
        for name in &lost {
            self.on_guest_deleted(name);
            self.new_puts.insert(name.clone());
            self.pass_changed = true;
        }
        lost
    }

    /// Both sides may have changed or made a file while the Mac folder was away, and no clock says
    /// which is newer: the Mac's is sent, and a Windows file that is no synced version stays beside
    /// it, unless it does already. So does the synced one where the drive lost it and holds an older
    /// file.
    fn keep_unsynced_guest_copies(&mut self) {
        for (name, entry) in &self.guest_file_entries_scratch {
            let Some(host) = self.host_files_scratch.get(name) else { continue };
            if self.records.contains_key(name) || self.guest_changed.contains_key(name) {
                continue;
            }
            let guest = share_mtime::guest_mtime_ms(&entry.mtime)
                .map(|mtime_ms| share_synced::SyncedVersion { size: entry.size, mtime_ms });
            let old = self.synced.get(name).is_some_and(|synced| {
                let lost_on_mac = host.mtime_ms < synced.mac_mtime_ms.unwrap_or(synced.last.mtime_ms);
                guest.is_some() && !lost_on_mac && (guest == Some(synced.last) || guest == synced.prev)
            });
            let same = guest.is_some_and(|guest| guest.size == host.size && guest.mtime_ms == host.mtime_ms);
            if !same && !old && !guest.is_some_and(|guest| self.kept_beside(name, guest)) {
                self.new_puts.insert(name.clone());
            }
        }
    }

    /// The folder that came back need not be the one that went: a file it lacks was not deleted in
    /// Windows, and an older one is not an edit of the synced one. Both are unknown again: the
    /// Mac's is sent, and a different Windows file stays beside it. A newer one is an edit as ever.
    fn forget_files_not_as_synced(&mut self) {
        let (listed, new_puts) = (&self.guest_file_entries_scratch, &mut self.new_puts);
        self.records.retain(|name, record| {
            let Some(entry) = listed.get(name) else { return false };
            let same = entry.size == record.size && record.guest_mtime.as_deref() == Some(entry.mtime.as_str());
            // Both times are in .NET's fixed-width form, which sorts by time.
            let synced = record.guest_mtime.clone().or_else(|| share_mtime::put_mtime(record.host_mtime_ms?));
            let known = same || synced.is_some_and(|synced| entry.mtime > synced);
            if !known {
                new_puts.insert(name.clone());
            }
            known
        });
    }

    /// The size and time the last guest listing gave `name`.
    pub fn listed_file(&self, name: &str) -> Option<(u64, &str)> {
        let entry = self.guest_file_entries_scratch.get(name)?;
        Some((entry.size, entry.mtime.as_str()))
    }

    #[cfg(test)]
    pub fn on_guest_listing<I>(&mut self, entries: I) -> Vec<SyncAction>
    where
        I: IntoIterator<Item = LsEntry>,
    {
        self.on_guest_listing_with(entries, true)
    }

    pub fn on_guest_listing_normalized<I>(&mut self, entries: I) -> Vec<SyncAction>
    where
        I: IntoIterator<Item = LsEntry>,
    {
        self.on_guest_listing_with(entries, false)
    }

    fn on_guest_listing_with<I>(&mut self, entries: I, normalize_names: bool) -> Vec<SyncAction>
    where
        I: IntoIterator<Item = LsEntry>,
    {
        let mut actions = Vec::new();
        self.present_scratch.clear();
        self.guest_file_entries_scratch.clear();
        let mut unseen = HashSet::new();

        for entry in entries {
            let LsEntry {
                name,
                size,
                is_dir,
                mtime,
            } = entry;
            let name = if normalize_names {
                normalize_rel(&name)
            } else {
                name
            };
            if name.is_empty() {
                continue;
            }
            self.present_scratch.insert(name.clone());
            if is_dir {
                if size == 1 {
                    unseen.insert(share_host_unseen::unseen_key(&name));
                }
                continue;
            }
            self.guest_file_entries_scratch
                .insert(name, GuestFileStat { size, mtime });
        }
        self.pass_changed |= unseen != self.guest_unseen;
        self.guest_unseen = unseen;
        // A contradictory row below a reparse directory is still unseen.
        let mut files = std::mem::take(&mut self.guest_file_entries_scratch);
        files.retain(|name, _| !self.guest_unseen_covers(name));
        self.guest_file_entries_scratch = files;
        self.alias_guest_renames();
        if !self.host_away {
            if self.listings == 0 {
                // Noted while the Mac folder was away, never fetched: this listing decides them.
                let records = &self.records;
                self.pending_guest_mtime.retain(|name, _| records.contains_key(name));
            }
            if !self.to_windows_only {
                self.prefer_changed_guest_copies();
            }
            if std::mem::take(&mut self.host_was_away) {
                self.keep_unsynced_guest_copies();
            }
        }
        if std::mem::take(&mut self.guest_root_lost) {
            self.forget_files_not_as_synced();
        }
        // A one-way share still needs a listing for aliases, adoption and safe PUTs.
        // Never plan a download, a Mac deletion or a pending Windows edit.
        if self.to_windows_only {
            return self.finish_listing(actions, false);
        }
        let held = self.pull_held_keys();
        self.drop_fetched_over_cap();
        self.drop_refused_writes();

        let max_bytes = self.max_bytes();
        for (name, entry) in &self.guest_file_entries_scratch {
            if entry.size > max_bytes {
                if self.guest_skip_seen.insert((
                    name.clone(),
                    entry.mtime.clone(),
                    SkipKey::TooLarge,
                )) {
                    actions.push(SyncAction::Skip {
                        name: name.clone(),
                        reason: SkipReason::TooLarge { size: entry.size, limit: max_bytes },
                    });
                }
                continue;
            }
            if self.pull_held(&held, name) {
                continue;
            }
            let changed = match self.records.get_mut(name) {
                Some(record)
                    if record.awaiting_guest_stamp
                        && entry.size == record.size
                        && record.host_mtime_ms.is_none_or(|expected| {
                            share_mtime::matches_put_mtime(&entry.mtime, expected)
                        }) =>
                {
                    // Only our expected size AND time identify a timed PUT landing.
                    record.guest_mtime = Some(entry.mtime.clone());
                    record.awaiting_guest_stamp = false;
                    self.pass_changed = true;
                    false
                }
                Some(record) => {
                    record.size != entry.size
                        || record.guest_mtime.as_deref() != Some(entry.mtime.as_str())
                }
                None => true,
            };
            if changed {
                // Noted even for a held host name, so a hold ending with the
                // host name gone fetches this edit instead of deleting it.
                self.pending_guest_mtime
                    .insert(name.clone(), entry.mtime.clone());
                if !self.host_held(name) {
                    actions.push(SyncAction::Get { name: name.clone() });
                }
            }
        }
        self.retain_guest_skips();

        let mut flagged = false;
        for (name, record) in &self.records {
            flagged |= record.flagged();
            if self.present_scratch.contains(name) {
                continue;
            }
            if record.host_write_failed {
                continue;
            }
            if self.pending_host_changed.contains(name) || self.host_held(name) {
                continue;
            }
            actions.push(SyncAction::DeleteHost { name: name.clone() });
        }
        self.finish_listing(actions, flagged)
    }

    fn finish_listing(&mut self, mut actions: Vec<SyncAction>, flagged: bool) -> Vec<SyncAction> {
        if self.host_away {
            // A later listing plans these again.
            actions.retain(|action| matches!(action, SyncAction::Skip { .. }));
        } else {
            self.listed = true;
            self.listings = self.listings.saturating_add(1);
        }
        self.end_pass(&actions, flagged);

        actions
    }

    pub fn on_guest_file(
        &mut self,
        name: String,
        bytes: Vec<u8>,
        mtime: Option<&str>,
    ) -> GuestFileOutcome {
        let size = bytes.len() as u64;
        match self.on_guest_version(name, size, fnv1a64(&bytes), mtime) {
            GuestVersion::AlreadySynced => GuestFileOutcome::AlreadySynced,
            GuestVersion::Skip(reason) => GuestFileOutcome::Skip(reason),
            GuestVersion::WriteHost => GuestFileOutcome::WriteHost(bytes),
        }
    }

    /// A fetched guest file known by its size and hash (a large one streams to the Mac
    /// without being held whole): whether the host copy must be written.
    pub fn on_guest_version(
        &mut self,
        name: String,
        size: u64,
        hash: u64,
        mtime: Option<&str>,
    ) -> GuestVersion {
        let name = normalize_rel(&name);
        if size > self.max_bytes() {
            return GuestVersion::Skip(self.refuse_over_cap(name, size, mtime));
        }
        let guest_mtime = mtime
            .map(str::to_string)
            .or_else(|| self.pending_guest_mtime.remove(&name));
        self.pending_host_changed.remove(&name);
        // A preferred copy keeps its guard (the Mac stat) until it is published, through retries
        // of a failed publish (share_synced.rs preferred_mac_stat).
        if let Some(record) = self.records.get_mut(&name) {
            if !record.host_write_failed && record.hash == Some(hash) {
                record.size = size;
                record.guest_mtime = guest_mtime;
                record.awaiting_guest_stamp = false;
                self.guest_changed.remove(&name);
                self.recovery_copies.remove(&name);
                self.note_same_bytes(name);
                return GuestVersion::AlreadySynced;
            }
        }
        self.records.insert(
            name,
            FileRecord {
                size,
                hash: Some(hash),
                host_mtime_ms: None,
                guest_mtime,
                awaiting_guest_stamp: false,
                host_write_failed: true,
                put_unconfirmed: false,
            },
        );
        GuestVersion::WriteHost
    }

    #[cfg(test)]
    pub fn note_host_stat(&mut self, name: &str, mtime_ms: u128) {
        self.on_host_write_succeeded(name, Some(mtime_ms));
    }

    pub fn on_host_write_succeeded(&mut self, name: &str, mtime_ms: Option<u128>) {
        let name = normalize_rel(name);
        let Some(record) = self.records.get_mut(&name) else {
            return;
        };
        record.host_write_failed = false;
        record.host_mtime_ms = mtime_ms;
        // Published: a preferred copy needs its guard no more.
        self.guest_changed.remove(&name);
        self.recovery_copies.remove(&name);
        // Both sides now hold this version (the Mac copy keeps the guest's time).
        // exFAT and FAT round that time, so each side's own is noted.
        let size = record.size;
        let guest_ms = record.guest_mtime.as_deref().and_then(share_mtime::guest_mtime_ms);
        if let Some(mac_ms) = mtime_ms {
            let mtime_ms = guest_ms.unwrap_or(mac_ms);
            self.note_synced(name.clone(), share_synced::SyncedVersion { size, mtime_ms });
            self.note_same_bytes(name);
        }
    }

    /// No file has synced either way yet, so an empty guest listing deletes nothing.
    pub fn has_synced(&self) -> bool {
        !self.records.is_empty()
    }

    /// A guest write or deletion may replace only this synced Mac version.
    pub fn synced_host_version(&self, name: &str) -> Option<MacVersion> {
        let record = self.records.get(&normalize_rel(name))?;
        Some(MacVersion { stat: (record.size, record.host_mtime_ms?), hash: record.hash })
    }

    /// The synced size and guest time (listed, or expected after a timed PUT).
    /// DEL and PUT carry them so the agent can protect a later Windows save.
    pub fn synced_guest_stat(&self, name: &str) -> Option<(u64, &str)> {
        let record = self.records.get(&normalize_rel(name))?;
        Some((record.size, record.guest_mtime.as_deref()?))
    }

    /// Forget a stale deletion baseline so the changed copy is fetched as a new file.
    pub fn on_guest_delete_changed(&mut self, name: &str) {
        self.on_guest_deleted(name);
        // A Mac recreation can be sent before that fetch. Its PUT must keep the Windows edit.
        self.new_puts.insert(normalize_rel(name));
    }

    /// The listed guest time of a file this engine knows.
    pub fn guest_mtime(&self, name: &str) -> Option<&str> {
        self.records.get(&normalize_rel(name))?.guest_mtime.as_deref()
    }

    pub fn on_guest_deleted(&mut self, name: &str) {
        let name = normalize_rel(name);
        // The listed copy is gone: it must never be adopted (share_adopt.rs).
        self.guest_file_entries_scratch.remove(&name);
        self.records.remove(&name);
        self.pending_host_changed.remove(&name);
        self.pending_guest_mtime.remove(&name);
        self.forget_synced(&name);
    }

    pub fn on_host_deleted(&mut self, name: &str) {
        let name = normalize_rel(name);
        self.guest_file_entries_scratch.remove(&name);
        self.records.remove(&name);
        self.pending_host_changed.remove(&name);
        self.pending_guest_mtime.remove(&name);
        self.forget_synced(&name);
    }
}

// FNV-1a 64, the content hash share sync compares file versions by.

pub const FNV1A64_START: u64 = 0xcbf29ce484222325;

pub fn fnv1a64(bytes: &[u8]) -> u64 {
    fnv1a64_continue(FNV1A64_START, bytes)
}

/// The hash of everything hashed into `hash` so far, then `bytes`.
pub fn fnv1a64_continue(mut hash: u64, bytes: &[u8]) -> u64 {
    for byte in bytes {
        hash ^= u64::from(*byte);
        hash = hash.wrapping_mul(0x100000001b3);
    }
    hash
}

#[path = "share_rel_path.rs"]
mod share_rel_path;
#[cfg(test)]
pub use share_rel_path::to_guest_rel;
pub use share_rel_path::{append_guest_rel_into, from_guest_rel, normalize_rel};
#[path = "share_guest_names.rs"]
mod share_guest_names;
pub use share_guest_names::{composed, guest_char, is_stand_in, key_from_guest};

#[path = "share_mtime.rs"]
pub mod share_mtime;
#[path = "share_adopt.rs"]
mod share_adopt;
#[path = "share_excluded.rs"]
mod share_excluded;
pub use share_excluded::is_share_excluded;
#[path = "share_synced.rs"]
pub mod share_synced;
#[path = "share_host_unseen.rs"]
mod share_host_unseen;
#[path = "share_listing.rs"]
mod share_listing;
#[path = "share_name_refusals.rs"]
mod share_name_refusals;
pub use share_name_refusals::RefusedNames;
#[path = "share_put_outcome.rs"]
mod share_put_outcome;
#[path = "share_size_cap.rs"]
mod share_size_cap;
#[path = "share_sync_host.rs"]
mod share_sync_host;
#[path = "share_sync_idle.rs"]
mod share_sync_idle;
#[path = "share_win_alias.rs"]
mod share_win_alias;
#[path = "share_win_names.rs"]
mod share_win_names;
pub use share_win_names::windows_key;
#[path = "share_write_failures.rs"]
mod share_write_failures;
#[cfg(test)]
use share_listing::parse_ls;
pub use share_listing::parse_ls_into;
pub use share_listing::ListingLimitError;
pub use share_listing::MAX_LISTING_BYTES;
pub use share_listing::MAX_LISTING_ENTRIES;

#[cfg(test)]
#[path = "share_sync_tests.rs"]
mod tests;
#[cfg(test)]
#[path = "share_sync_failure_tests.rs"]
mod failure_tests;
#[cfg(test)]
#[path = "share_sync_windows_name_tests.rs"]
mod windows_name_tests;
