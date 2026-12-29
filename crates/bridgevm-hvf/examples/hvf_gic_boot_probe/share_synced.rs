//! What synced across sessions, kept beside the VM's UEFI vars (agent_console/share/
//! share_sync_file.rs), so a new session can tell a guest edit from a stale guest copy without
//! comparing clocks.
//!
//! A new session knows no synced file, and its first listing let the Mac win for every name
//! both sides hold: a Windows edit the last session had not copied to the Mac yet (a large copy
//! a guest restart or a crash cut off) was overwritten by the older Mac copy. Each name keeps
//! its last and previous synced version (size and Windows modification time, plus the Mac time
//! when a same-content save left it different), and every PUT is marked before it can touch the guest copy
//! until it is confirmed. At the first listing, a name whose Mac copy is still the last synced
//! one, whose guest copy is neither that nor the previous one and that is not marked is a guest
//! edit: it is fetched, not overwritten, unless the Mac file changes first (fetched with the Mac
//! file's own bytes, it is not written over it: on_host_copy_same). Anything else, an
//! unknown name, a marked name, a guest copy back at the previous version, a changed Mac file,
//! keeps the Mac winning as before. After an unclean stop the edit cannot be told from a copy
//! Windows lost in its cache: the Mac copy stays and the guest copy is kept beside it (recovery);
//! the kept version then counts as the previous one (on_recovery_copy_kept).
//!
//! A confirmed transfer is not yet on the guest's disk: a PUT's data and the guest's own edit
//! (that a GET just copied) can sit in Windows' cache, and a force-stop or a probe kill then
//! brings back a cut-short copy with the guest's time. So a name stays marked for `SYNC_SETTLE`
//! after a confirmed PUT and after its fetched copy is published (marked on disk before the
//! publish). A fetch under way is not marked: a copy a restart cut off stays fetchable. After an
//! unclean stop (a Force Stop, a crash, a guest restart) a marked name's differing guest copy may
//! as well be a genuine edit made inside that window, or one whose publish failed after its mark
//! (#643, #648): it is kept beside the Mac copy too, whatever versions reached the disk (they
//! follow the mark by about a second). After a clean stop the marks left are PUTs the host chose
//! to send (share_sync_file.rs finish_clean retires the others): the Mac wins.

use super::*;
use std::time::{Duration, Instant};

/// How long a name stays marked after a PUT or a fetch completes: well past Windows' lazy writer
/// (dirty pages written within about a second, then every second) and the NTFS log flush, so the
/// guest copy both sides now share is on the guest's disk before it can be told from an edit.
pub const SYNC_SETTLE: Duration = Duration::from_secs(20);

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct SyncedVersion {
    pub size: u64,
    pub mtime_ms: u128,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct SyncedFile {
    pub last: SyncedVersion,
    pub prev: Option<SyncedVersion>,
    /// A same-content save changes one clock without transferring anything.
    /// When absent, the Mac and Windows copies both have last.mtime_ms.
    pub mac_mtime_ms: Option<u128>,
}

impl ShareSync {
    /// An additional folder never fetches Windows files. Keep its confirmed versions
    /// at session end so an unchanged source leaves an edit in Windows in place.
    pub fn take_copy_versions(&mut self, powered_off: bool) -> (HashMap<String, SyncedFile>, HashSet<String>) {
        debug_assert!(self.to_windows_only);
        if powered_off { self.retire_confirmed_marks(); }
        (std::mem::take(&mut self.synced), self.marks.drain().map(|(name, _)| name).collect())
    }

    /// The state a previous session left (empty when there is none or it cannot be trusted).
    /// What an earlier session left: a loaded mark holds until this session syncs the name.
    pub fn load_synced(&mut self, files: HashMap<String, SyncedFile>, marks: HashSet<String>) {
        self.synced = files;
        self.marks = marks.into_iter().map(|name| (name, None)).collect();
    }

    /// Before a PUT of `name` goes out (the caller puts the mark on disk first).
    pub fn mark_put(&mut self, name: &str) {
        self.marks.insert(normalize_rel(name), None);
    }

    /// A PUT of `name` may follow soon (the caller marks it on disk with the PUT it is about to
    /// send, in one write): marked until `now + SYNC_SETTLE` unless it is marked already.
    pub fn mark_ahead(&mut self, name: &str, now: Instant) -> bool {
        let key = normalize_rel(name);
        if self.marks.contains_key(&key) {
            return false;
        }
        self.marks.insert(key, Some(now + SYNC_SETTLE));
        true
    }

    /// `name`'s copy is settling until `now + SYNC_SETTLE` (the caller has it marked on disk).
    pub fn mark_settling(&mut self, name: &str, now: Instant) {
        self.marks.insert(normalize_rel(name), Some(now + SYNC_SETTLE));
    }

    /// Settled marks leave (the next versions write drops them on disk): their names.
    pub fn expire_marks(&mut self, now: Instant) -> Vec<String> {
        self.expire_marks_when(|until| until <= now)
    }

    pub fn retire_confirmed_marks(&mut self) -> Vec<String> {
        self.expire_marks_when(|_| true)
    }

    fn expire_marks_when(&mut self, expired_at: impl Fn(Instant) -> bool) -> Vec<String> {
        let mut expired = Vec::new();
        self.marks.retain(|name, until| {
            let keep = until.is_none_or(|until| !expired_at(until));
            if !keep {
                expired.push(name.clone());
            }
            keep
        });
        self.synced_dirty |= !expired.is_empty();
        expired
    }

    #[cfg(test)]
    pub fn marked(&self, name: &str) -> bool {
        self.marks.contains_key(name)
    }

    /// A PUT of the Mac version (`size`, `mtime_ms`) confirmed: the guest holds it, with the
    /// Mac's time when one was sent (otherwise no version both sides share is known). It settles.
    pub fn put_confirmed(&mut self, name: &str, size: u64, mtime_ms: Option<u128>, now: Instant) {
        let key = normalize_rel(name);
        self.recovery_puts.remove(&key);
        self.marks.insert(key.clone(), Some(now + SYNC_SETTLE));
        match mtime_ms {
            Some(mtime_ms) => self.note_synced(key, SyncedVersion { size, mtime_ms }),
            None => self.forget_synced(&key),
        }
    }

    pub(super) fn note_synced(&mut self, name: String, version: SyncedVersion) {
        let prev = match self.synced.get(&name) {
            Some(file) if file.last == version && file.mac_mtime_ms.is_none() => return,
            Some(file) if file.last == version => file.prev,
            Some(file) => Some(file.last),
            None => None,
        };
        let file = SyncedFile { last: version, prev, mac_mtime_ms: None };
        self.synced.insert(name.clone(), file);
        self.synced_changes.insert(name, Some(file));
        self.synced_dirty = true;
    }

    /// The content matched, so keep the previous revision for rollback.
    /// Remember each copy's own time instead of treating a touch as an edit.
    pub(super) fn note_same_bytes(&mut self, name: String) {
        let (Some(file), Some(record)) = (self.synced.get_mut(&name), self.records.get(&name)) else {
            return;
        };
        let Some(mac) = record.host_mtime_ms else { return };
        if let Some(guest) = record.guest_mtime.as_deref().and_then(share_mtime::guest_mtime_ms) {
            file.last.mtime_ms = guest;
        }
        file.mac_mtime_ms = (mac != file.last.mtime_ms).then_some(mac);
        self.synced_changes.insert(name, Some(*file));
        self.synced_dirty = true;
    }

    pub(super) fn forget_synced(&mut self, name: &str) {
        if self.synced.remove(name).is_some() {
            self.synced_changes.insert(name.to_string(), None);
            self.synced_dirty = true;
        }
    }

    /// The versions changed since the last call, when anything (marks too) changed.
    pub fn take_synced_changes(&mut self) -> Option<Vec<(String, Option<SyncedFile>)>> {
        if !std::mem::take(&mut self.synced_dirty) {
            return None;
        }
        Some(self.synced_changes.drain().collect())
    }

    /// The session's first applied listing (it ends the wait, share_adopt.rs): a guest edit
    /// of a name whose Mac copy is the last synced version is fetched, not held for the Mac
    /// copy. After an unclean stop, a marked name's differing guest copy is kept beside the Mac
    /// copy (recovery) even when its versions did not reach the disk with its mark or the Mac
    /// copy is newer. A later listing without the name gives the preference up the way a refused
    /// publish does (on_host_copy_kept), so the Mac file is sent again, also when that copy's
    /// publish had failed and waited for a retry.
    pub(super) fn prefer_changed_guest_copies(&mut self) {
        let listed = &self.guest_file_entries_scratch;
        self.recovery_copies.retain(|name, first| listed.get(name) == Some(first));
        let gone: Vec<String> = (self.guest_changed.keys())
            .filter(|name| !listed.contains_key(*name))
            .cloned()
            .collect();
        self.pass_changed |= !gone.is_empty();
        for name in gone {
            self.on_host_copy_kept(&name);
        }
        let listed = &self.guest_file_entries_scratch;
        if self.listings > 0 {
            return;
        }
        for (name, entry) in listed {
            if self.records.contains_key(name) {
                continue;
            }
            let Some(host) = self.host_files_scratch.get(name) else {
                continue;
            };
            let (synced, marked) = (self.synced.get(name), self.marks.contains_key(name));
            let mac = SyncedVersion { size: host.size, mtime_ms: host.mtime_ms };
            let unknown = synced.is_none_or(|file| {
                file.last.size != mac.size || file.mac_mtime_ms.unwrap_or(file.last.mtime_ms) != mac.mtime_ms
            });
            let Some(mtime_ms) = share_mtime::guest_mtime_ms(&entry.mtime) else {
                continue;
            };
            let guest = SyncedVersion { size: entry.size, mtime_ms };
            if guest == mac || synced.is_some_and(|synced| guest == synced.last || Some(guest) == synced.prev) {
                continue;
            }
            if (marked && !self.previous_unclean) || (!marked && unknown) {
                // The Mac copy wins, but this Windows version never reached the Mac: its PUT names no
                // version it may replace, so the agent keeps it as "(Windows copy)". Without a synced
                // version (the first start, a restored snapshot) only one newer than the Mac's is.
                if (synced.is_some() || mtime_ms > host.mtime_ms) && !self.kept_beside(name, guest) {
                    self.new_puts.insert(name.clone());
                }
                continue;
            }
            self.pending_host_changed.remove(name);
            self.guest_changed.insert(name.clone(), *host);
            if self.previous_unclean {
                self.recovery_copies.insert(name.clone(), entry.clone());
                self.recovery_puts.insert(name.clone());
            }
        }
    }

    /// The Mac folder already has this Windows version as "<stem> (Windows copy)<ext>" or a numbered
    /// one: with Discard changes on, every start brings the same old Windows file back. exFAT rounds
    /// the copy's time down to 10 ms and FAT to 2 s.
    pub(super) fn kept_beside(&self, name: &str, guest: SyncedVersion) -> bool {
        let leaf = name.rfind('/').map_or(0, |slash| slash + 1);
        let dot = name[leaf..].rfind('.').map_or(name.len(), |dot| leaf + dot);
        let (stem, extension) = (format!("{} (Windows copy", &name[..dot]), &name[dot..]);
        self.host_files_scratch.iter().any(|(copy, file)| {
            let same_time = [1, 10, 2_000].iter().any(|step| file.mtime_ms == guest.mtime_ms / step * step);
            if file.size != guest.size || !same_time {
                return false;
            }
            // Match only the labels the agent creates. A prefix match can mistake an
            // unrelated file (even one in another directory) for the only backup.
            let Some(label) = copy.strip_prefix(&stem).and_then(|s| s.strip_suffix(extension)).and_then(|s| s.strip_suffix(')')) else {
                return false;
            };
            label.is_empty() || label.strip_prefix(' ').is_some_and(|n| {
                !n.starts_with(['0', '+']) && n.parse::<u64>().is_ok_and(|number| number >= 2)
            })
        })
    }

    /// A guest edit preferred at the first listing: the Mac copy is not sent over it.
    pub(super) fn guest_copy_preferred(&self, name: &str) -> bool {
        self.guest_changed.contains_key(name)
    }

    /// For the publish of a fetched copy of `name`: the Mac file's size and time when its guest
    /// edit was preferred, kept until a publish succeeds (through retries of a failed one) or the
    /// preference goes. The copy is published only over that same file, checked right before the
    /// rename: a Mac edit made since (scans wait while the fetch runs) wins, as it did before the
    /// synced state. None for an ordinary fetch, which keeps its behaviour from before the state.
    pub fn preferred_mac_stat(&self, name: &str) -> Option<(u64, u128)> {
        let stat = self.guest_changed.get(&normalize_rel(name))?;
        Some((stat.size, stat.mtime_ms))
    }

    /// A preferred copy turned out to hold the bytes of the Mac file `mac` (size, time) it was
    /// preferred to, so it was not published (#651: an agent from before putmtime keeps its own
    /// write time on an upload). Keep both clocks just as for a same-content save during sync.
    pub fn on_host_copy_same(&mut self, name: &str, mac: (u64, u128), now: Instant) {
        let name = normalize_rel(name);
        // A crash may have left only the mark. Exact agreement finishes recovery
        // without a PUT and saves both clocks even when no version was recorded.
        if self.recovery_copies.remove(&name).is_some() {
            self.recovery_puts.remove(&name);
            if self.marks.contains_key(&name) { self.mark_settling(&name, now); }
            // A new revision needs a baseline. A touch of the last Mac version
            // must NOT evict its predecessor, which can still return on rollback.
            if self.synced.get(&name).is_none_or(|file| {
                (file.last.size, file.mac_mtime_ms.unwrap_or(file.last.mtime_ms)) != mac
            }) {
                self.on_host_write_succeeded(&name, Some(mac.1));
                return;
            }
        }
        self.guest_changed.remove(&name);
        let Some(record) = self.records.get_mut(&name) else {
            return;
        };
        record.host_write_failed = false;
        record.host_mtime_ms = Some(mac.1);
        self.note_same_bytes(name);
    }

    /// A recovery copy of `name` is kept beside the Mac file, which is sent back next (the caller
    /// saves the versions now, before that PUT's mark). The Mac version is last, the kept guest
    /// version (size and listed time) previous. A stop before that PUT is confirmed leaves
    /// the guest copy at the kept version, and the next one takes it for no edit (the Mac copy is
    /// sent again) instead of keeping a second, identical copy (#675). A guest copy changed since
    /// is neither version and is kept or fetched as before.
    pub fn on_recovery_copy_kept(&mut self, name: &str) {
        let name = normalize_rel(name);
        let mac = self.guest_changed.get(&name).copied();
        let kept = self.records.get(&name).and_then(|record| {
            let mtime_ms = share_mtime::guest_mtime_ms(record.guest_mtime.as_deref()?)?;
            Some(SyncedVersion { size: record.size, mtime_ms })
        });
        self.on_host_copy_kept(&name);
        let (Some(mac), Some(kept)) = (mac, kept) else {
            return;
        };
        let file = SyncedFile { last: SyncedVersion { size: mac.size, mtime_ms: mac.mtime_ms }, prev: Some(kept), mac_mtime_ms: None };
        self.synced.insert(name.clone(), file);
        self.synced_changes.insert(name, Some(file));
        self.synced_dirty = true;
    }

    /// A preferred copy is not to be published (the Mac file changed, seen by its publish or by
    /// a scan, or the guest no longer lists the copy): the Mac copy wins. The only way a guard
    /// goes other than a publish or the guest copy turning out to be the synced one. The record
    /// no longer waits for a host write and no longer matches the Mac file, so the scan sends
    /// it; until then it is pending, so it is neither fetched over nor, absent from a listing,
    /// taken for a guest deletion (when the last scan saw the Mac file).
    pub fn on_host_copy_kept(&mut self, name: &str) {
        let name = normalize_rel(name);
        self.guest_changed.remove(&name);
        self.recovery_copies.remove(&name);
        if let Some(record) = self.records.get_mut(&name) {
            record.host_write_failed = false;
            record.host_mtime_ms = None;
            if self.host_files_scratch.contains_key(&name) {
                self.pending_host_changed.insert(name);
            }
        }
    }
}
