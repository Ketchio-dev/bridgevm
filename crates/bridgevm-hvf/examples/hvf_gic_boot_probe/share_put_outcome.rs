//! Host-to-guest PUT outcomes. From the moment a PUT is issued until its PUTOK
//! the guest copy is unknown (an agent from before 2026-11-12 truncated it
//! before writing) and the record's hash no longer describes it: the next host
//! scan re-sends the host file even when its bytes and stat match the record
//! (say `git checkout` or `cp -p` restored them). Nor is the guest copy pulled
//! back meanwhile: it would replace the Mac version still on its way, as a
//! fetch guards only against Mac edits made after its listing. A Windows save
//! made meanwhile is kept instead by the agent, as "(Windows copy)", since the
//! PUT carries the guest version last synced (share.rs). A refused PUT is sent
//! again after a wait or once its host file changes, never every tick.

use super::*;
use std::time::{Duration, Instant};

/// The first wait before a refused PUT is sent again; it doubles with each refusal of the same
/// Mac version, up to `LONGEST_PUT_RETRY`.
const FIRST_PUT_RETRY: Duration = Duration::from_secs(5);
const LONGEST_PUT_RETRY: Duration = Duration::from_secs(300);

/// A PUT the guest refused: the Mac version it was for, and when it is sent again.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct RefusedPut {
    pub(super) stat: HostFileStat,
    wait: Duration,
    retry_at: Instant,
    /// The wait is over: the next host pass sends the file again.
    pub(super) due: bool,
}

impl ShareSync {
    pub fn on_put_ok_with_mtime(&mut self, name: String, size: u64, hash: u64, mtime_ms: Option<u128>) {
        let key = normalize_rel(&name);
        self.on_put_ok(name, size, hash);
        let record = self.records.get_mut(&key).unwrap();
        record.host_mtime_ms = mtime_ms;
        // Another Mac save or deletion can reach Windows before the next listing.
        // A putmtime agent already told us which stamp to check at replacement.
        if self.guest_applies_put_mtime {
            record.guest_mtime = mtime_ms.and_then(share_mtime::put_mtime);
        }
    }

    pub fn on_put_ok(&mut self, name: String, size: u64, hash: u64) {
        let name = normalize_rel(&name);
        self.pending_host_changed.remove(&name);
        self.pending_guest_mtime.remove(&name);
        self.put_rejected.remove(&name);
        self.new_puts.remove(&name);
        self.records.insert(
            name,
            FileRecord {
                size,
                hash: Some(hash),
                host_mtime_ms: None,
                guest_mtime: None,
                awaiting_guest_stamp: true,
                host_write_failed: false,
                put_unconfirmed: false,
            },
        );
    }

    /// The guest refused a PUT: a Windows app holds the file, the guest disk is full, or
    /// Windows rejects the name. The agent's message does not tell these apart, so each is
    /// taken as passing: the scanned host version is sent again after a wait (5 s, doubling
    /// with each refusal of that version up to 5 min) or as soon as the Mac file changes, not
    /// every tick ahead of LSR. Until then the guest copy is not pulled back.
    pub fn on_put_rejected(&mut self, name: &str, now: Instant) {
        let name = normalize_rel(name);
        let Some(stat) = self.host_files_scratch.get(&name).copied() else {
            return;
        };
        let wait = match self.put_rejected.get(&name) {
            Some(refused) if refused.stat == stat => (refused.wait * 2).min(LONGEST_PUT_RETRY),
            _ => FIRST_PUT_RETRY,
        };
        let retry_at = now + wait;
        self.put_rejected.insert(name, RefusedPut { stat, wait, retry_at, due: false });
    }

    /// Setup of a host pass: refused PUTs whose wait is over are sent again by it.
    pub fn retry_refused_puts(&mut self, now: Instant) {
        for refused in self.put_rejected.values_mut() {
            if !refused.due && refused.retry_at <= now {
                refused.due = true;
                self.pass_changed = true;
            }
        }
    }

    /// Before a listing is applied: the names whose PUT the service holds, queued or in flight
    /// (or a large one under way). Taken from the transfers themselves, each time, so a name is
    /// never fetched while its PUT may still go out, and leaves as the transfer ends, whichever
    /// way: confirmed, refused, abandoned, or with the session. The record and pending sets may
    /// drop such a name sooner (on_host_file clears its pending mark, and a name new this
    /// session has no record until PUTOK), and a PUT can wait long now (share_state.rs).
    pub fn set_puts_under_way(&mut self, names: impl IntoIterator<Item = String>) {
        let names: HashSet<String> = names.into_iter().map(|name| normalize_rel(&name)).collect();
        self.pass_changed |= names != self.puts_under_way;
        self.puts_under_way = names;
    }

    /// Windows keys, because the guest may store a held host name in another case.
    pub(super) fn pull_held_keys(&self) -> HashSet<String> {
        let unconfirmed = self
            .records
            .iter()
            .filter(|(_, record)| record.put_unconfirmed);
        (self.pending_host_changed.iter())
            .chain(self.put_rejected.keys())
            .chain(self.puts_under_way.iter())
            .chain(unconfirmed.map(|(name, _)| name))
            .map(|name| share_win_names::windows_key(name))
            .collect()
    }

    /// The host version is not on the guest yet (queued, refused or otherwise
    /// unconfirmed): never pull the guest copy back over it, nor keep it as a
    /// guest edit.
    pub(super) fn pull_held(&self, held: &HashSet<String>, name: &str) -> bool {
        !held.is_empty() && held.contains(&share_win_names::windows_key(name))
    }
}
