//! Bounded guest directory snapshots; a refused snapshot never implies deletion, and only an
//! applied one ends a new session's wait (share_adopt.rs). One refused for its size pauses the
//! share (share_listing_pause.rs). An unchanged one comes as LSSAME (share_listing_same.rs).

use super::*;
use crate::agent_console::harness_protocol::MAX_AGENT_LINE_BYTES;
use crate::agent_console::listing_same::{usable_gen, MAX_LISTING_GEN_BYTES};

// A listing at its byte bound, in base64 after `LSOK ` and with its gen, fits one agent line:
// one past the bound is refused for its length below, not discarded unread.
const _: () = assert!(
    "LSOK ".len() + share_sync::MAX_LISTING_BYTES.div_ceil(3) * 4 + 1 + MAX_LISTING_GEN_BYTES + " keepcopy".len()
        < MAX_AGENT_LINE_BYTES
);

impl AgentConsoleHarness {
    pub(in crate::agent_console) fn handle_share_listing_reply(&mut self, line: &str) {
        if let Some(number) = self.share.as_ref().and_then(|s| s.copy_number) {
            // LSCOPY leaves the two-way root and its watcher alone. Only Guest Tools
            // that preserve a Windows edit understand this request.
            if let Some((b64, id)) = line.strip_prefix("COPYLS ").and_then(|r| r.split_once(' ')) {
                if id.parse::<usize>() != Ok(number) { return; }
                self.apply_share_listing(b64, None);
            } else if line == format!("ERR LSCOPY {number}") {
                self.share.as_mut().unwrap().note_listing_failed();
            } else if parse_out_line(line).is_some_and(|(exit, _)| exit == 255) {
                self.share.as_mut().unwrap().note_copy_tools_missing();
            } else {
                return;
            }
            self.complete_in_flight();
            return;
        }
        if line.starts_with("ERR LSCOPY ") { return; }
        // The first full listing confirms conflict handling even on resume without READY.
        // Early agents decode the entire argument as the path. That failure says nothing
        // about whether the folder exists, so don't ask Windows to make one.
        if let Some(share) = self.share.as_mut() {
            if (share.engine.to_windows_only() && line.starts_with("LSOK ") && !line.ends_with(" keepcopy"))
                || (line.starts_with("ERR LSR ") && line.contains("FromBase64String"))
            {
                share.listing_same.forget();
                if share.engine.has_synced() {
                    share.engine.for_pass().note_guest_root_lost();
                }
                share.note_copy_tools_missing();
                self.complete_in_flight();
                return;
            }
        }
        if let Some(rest) = line.strip_prefix("LSOK ") {
            let rest = rest.strip_suffix(" keepcopy").unwrap_or(rest);
            // `LSOK <b64> <gen>` from an agent asked with a gen (share_listing_same.rs).
            let (b64, gen) = rest.split_once(' ').map_or((rest, None), |(b64, gen)| (b64, Some(gen)));
            self.apply_share_listing(b64, gen);
            self.complete_in_flight();
        } else if let Some(gen) = line.strip_prefix("LSSAME ") {
            self.reapply_share_listing(gen);
            self.complete_in_flight();
        } else if line.starts_with("ERR") {
            if let Some(share) = self.share.as_mut() {
                share.listing_same.forget();
                // Before a first listing, one that still fails once the host made the folder
                // (access denied, a drive Windows lacks) is said too: nothing syncs, and every
                // Mac file waits for a listing anyway.
                let still_failing = share.guest_root_create_sent && !share.engine.applied_listing();
                if share.engine.has_synced() || still_failing {
                    share.note_listing_failed();
                }
            }
            // A folder that is there but cannot be listed may hold newer Windows copies: the
            // waiting Mac files stay back. A missing one is created; its empty listing ends the wait.
            println!("BVAGENT SHARE ls-error {line}");
            self.complete_in_flight();
            self.create_guest_share_root_once();
        } else if parse_out_line(line).is_some_and(|(exit, _)| exit == 255) {
            if !self.share_old_agent_warned {
                println!("BVAGENT SHARE agent-too-old (needs v3-share2); share disabled");
                self.share_old_agent_warned = true;
            }
            self.share = None;
            self.queue.retain(|req| !is_share_req(req));
            self.complete_in_flight();
        }
    }

    /// A reply past the line bound is discarded unread (harness_protocol.rs). The reply to a
    /// listing is then one too large: it pauses the share like any listing refused for its
    /// size, and the request ends instead of waiting for a reply that never comes.
    pub(in crate::agent_console) fn share_listing_line_too_long(&mut self) {
        if !matches!(self.in_flight, Some((ServiceReq::ShareLs, _))) {
            return;
        }
        println!("BVAGENT SHARE ls-error <listing-line-limit limit={MAX_AGENT_LINE_BYTES}>");
        if let Some(share) = self.share.as_mut() {
            share.listing_same.note_whole();
            let bytes = MAX_AGENT_LINE_BYTES / 4 * 3;
            share.note_listing_refused(share_sync::ListingLimitError::TooManyBytes { bytes });
        }
        self.complete_in_flight();
    }

    /// Only a PUT made the guest folder, so with an empty Mac folder Windows
    /// never got one. Until a file has synced an empty listing deletes
    /// nothing, so a failed listing may create the folder; never later, when
    /// a folder the user deleted would come back empty and empty the Mac one.
    fn create_guest_share_root_once(&mut self) {
        let Some(share) = self.share.as_mut() else {
            return;
        };
        if share.guest_root_create_sent || share.engine.has_synced() {
            return;
        }
        share.guest_root_create_sent = true;
        let mut path = String::new();
        base64_encode_into(share.guest_dir.as_bytes(), &mut path);
        let script = format!(
            "[void][IO.Directory]::CreateDirectory([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('{path}')))"
        );
        println!("BVAGENT SHARE create-guest-folder");
        self.queue
            .push_back(ServiceReq::Ctl(crate::agent_console::desktop_switch::powershell_command(&script)));
    }

    /// The names of the PUTs the service holds now: held for their marks, queued, in flight,
    /// or the large one under way (ShareSync::set_puts_under_way).
    fn share_puts_under_way(&self) -> Vec<String> {
        let Some(share) = self.share.as_ref() else {
            return Vec::new();
        };
        let put = |req: &ServiceReq| match req {
            ServiceReq::SharePut { name, .. } => Some(name.clone()),
            _ => None,
        };
        let mut names: Vec<String> = share.held_put.iter().filter_map(put).collect();
        names.extend(self.queue.iter().filter_map(put));
        names.extend(self.in_flight.iter().filter_map(|(req, _)| put(req)));
        if let Some(BigTransfer::Put(big)) = share.big.as_ref() {
            names.push(big.name.clone());
        }
        names
    }

    fn apply_share_listing(&mut self, b64: &str, gen: Option<&str>) {
        if let Some(share) = self.share.as_mut() {
            share.listing_same.note_whole();
        }
        let max_encoded = share_sync::MAX_LISTING_BYTES.div_ceil(3) * 4;
        if b64.len() > max_encoded {
            println!(
                "BVAGENT SHARE ls-error <listing-encoded-limit bytes={} limit={max_encoded}>",
                b64.len()
            );
            if let Some(share) = self.share.as_mut() {
                let bytes = b64.len() / 4 * 3;
                share.note_listing_refused(share_sync::ListingLimitError::TooManyBytes { bytes });
            }
            return;
        }
        let bytes = match base64_decode(b64) {
            Ok(bytes) => bytes,
            Err(error) => {
                println!("BVAGENT SHARE ls-error <base64 decode error: {error:?}>");
                return;
            }
        };
        if bytes.len() > share_sync::MAX_LISTING_BYTES {
            let error = share_sync::ListingLimitError::TooManyBytes { bytes: bytes.len() };
            report_listing_limit(error);
            if let Some(share) = self.share.as_mut() {
                share.note_listing_refused(error);
            }
            return;
        }
        let gen = gen.filter(|gen| usable_gen(gen)).map(str::to_owned);
        self.apply_listing_bytes(&bytes, gen);
    }

    /// LSSAME: the agent would send the kept listing's line again; it is applied again, unless
    /// its last pass was idle and nothing touched the engine since (share_idle.rs).
    fn reapply_share_listing(&mut self, gen: &str) {
        let puts = self.share_puts_under_way();
        let Some(share) = self.share.as_mut() else {
            return;
        };
        let Some(listing) = share.listing_same.same(gen) else {
            println!("BVAGENT SHARE ls-error <listing-same-unknown>");
            return;
        };
        share.note_listing_applied();
        if puts.is_empty() && share.guest_plan_unchanged(listing) {
            share.check_skipped_guest_pass(share.listing_same.kept_entries());
            share.engine.for_pass().note_unchanged_listing();
            return;
        }
        // Its refused names were reported, and its keys and names are kept (key_guest_listing).
        share.engine.for_pass().set_puts_under_way(puts);
        let entries = share.listing_same.kept_entries().iter().cloned();
        let actions = share.engine.for_pass().on_guest_listing_normalized(entries);
        share.note_guest_pass(Some(listing));
        self.queue_listing_actions(actions);
    }

    /// Parse and apply a decoded listing within its byte bound; with a gen it is kept.
    fn apply_listing_bytes(&mut self, bytes: &[u8], gen: Option<String>) {
        let listing = match std::str::from_utf8(bytes) {
            Ok(listing) => listing,
            Err(_) => {
                println!("BVAGENT SHARE ls-error <listing-invalid-utf8>");
                return;
            }
        };
        let puts = self.share_puts_under_way();
        let Some(share) = self.share.as_mut() else {
            return;
        };
        let refused = match share_sync::parse_ls_into(listing, &mut share.guest_ls_scratch) {
            Ok(refused) => refused,
            Err(error) => {
                report_listing_limit(error);
                share.note_listing_refused(error);
                return;
            }
        };
        share.note_listing_applied();
        // The guest pass and its setup (share_idle.rs); no pass reads the refused names.
        for line in refused_name_lines(share.engine.for_pass(), &refused) {
            println!("{line}");
        }
        // A temporary's exact name (host_destination.rs) is neither fetched nor, absent, deleted;
        // nor is OS metadata (share_excluded.rs), folder or file.
        share.guest_ls_scratch.retain(|entry| {
            !share_sync::is_share_excluded(&entry.name)
                && (entry.is_dir || !host_destination::is_share_temporary(&entry.name))
        });
        share.key_guest_listing();
        share.engine.for_pass().set_puts_under_way(puts);
        let engine = share.engine.for_pass();
        let actions = match gen {
            Some(_) => engine.on_guest_listing_normalized(share.guest_ls_scratch.iter().cloned()),
            None => engine.on_guest_listing_normalized(share.guest_ls_scratch.drain(..)),
        };
        let mut kept = None;
        if let Some(gen) = gen {
            let serial = share.new_idle_input();
            share.listing_same.keep(gen, std::mem::take(&mut share.guest_ls_scratch), serial);
            kept = Some(serial);
        }
        share.note_guest_pass(kept);
        self.queue_listing_actions(actions);
    }

    fn queue_listing_actions(&mut self, actions: Vec<SyncAction>) {
        for action in actions {
            match action {
                SyncAction::Get { name } => {
                    if let Some(share) = self.share.as_mut() {
                        if !share.fetch_mac.contains_key(&name) {
                            // A Mac save may already be on disk but not in our last walk.
                            // Replace only the version we synced (or preferred at restart),
                            // never take a fresh stat here as permission to overwrite it.
                            // on_guest_version replaces the record with the incoming hash.
                            let mac = share.engine.preferred_mac_stat(&name).map(Into::into)
                                .or_else(|| share.engine.synced_host_version(&name));
                            share.fetch_mac.insert(name.clone(), mac);
                        }
                    }
                    self.queue.push_back(ServiceReq::ShareGet { name });
                }
                SyncAction::DeleteHost { name } => self.queue.push_back(ServiceReq::ShareDel {
                    name,
                    direction: ShareDelDirection::GuestToHost,
                }),
                SyncAction::DeleteGuest { name } => self.queue.push_back(ServiceReq::ShareDel {
                    name,
                    direction: ShareDelDirection::HostToGuest,
                }),
                SyncAction::Skip { name, reason } => {
                    if let Some(share) = self.share.as_ref() {
                        share.print_skip(&name, reason);
                    }
                }
            }
        }
    }
}

/// The skip report for guest listing names the host name limits refused: at
/// most `REFUSED_SHOWN` lines, each a fixed reason and a byte length but
/// never the name, then one count line, so a hostile listing cannot flood
/// run.log. No lines when nothing was refused or the same names were refused
/// by the previous listing, so a listing polled again is reported once.
pub(in crate::agent_console) fn refused_name_lines(
    engine: &mut ShareSync,
    refused: &share_sync::RefusedNames,
) -> Vec<String> {
    if !engine.refused_names_changed(refused) || refused.count == 0 {
        return Vec::new();
    }
    let mut lines: Vec<String> = refused
        .shown
        .iter()
        .map(|(reason, bytes)| format!("BVAGENT SHARE skip <guest-name> {reason} {bytes}"))
        .collect();
    lines.push(format!(
        "BVAGENT SHARE skip <guest-names> over-host-limits {}",
        refused.count
    ));
    lines
}

/// Listing refusal diagnostics contain fixed reasons and numeric bounds only.
fn report_listing_limit(error: share_sync::ListingLimitError) {
    let limit = match error {
        share_sync::ListingLimitError::TooManyBytes { .. } => Some(share_sync::MAX_LISTING_BYTES),
        share_sync::ListingLimitError::TooManyEntries { .. } => {
            Some(share_sync::MAX_LISTING_ENTRIES)
        }
        share_sync::ListingLimitError::InvalidRow { .. } => None,
    };
    if let Some(limit) = limit {
        println!("BVAGENT SHARE ls-error <listing-limit {error:?} limit={limit}>");
    } else {
        println!("BVAGENT SHARE ls-error <listing-invalid {error:?}>");
    }
}
