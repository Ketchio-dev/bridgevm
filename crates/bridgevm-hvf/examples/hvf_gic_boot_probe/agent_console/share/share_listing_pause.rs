//! A guest listing refused for its size pauses the share. Live (share-bigloss-20261111, a
//! folder of 4200 files): every listing was refused, so a Windows edit never reached the Mac,
//! and the next session sent every Mac file over it. Without a listing the host cannot tell a
//! newer Windows edit, so while the latest listing is refused for its size no PUT and no guest
//! deletion goes out (share_host_change.rs), and nothing comes from Windows, which only a
//! listing plans. A new session's Mac files keep waiting for its first applied listing
//! (share_adopt.rs). Once a listing is applied (the folder got smaller) the share goes on as
//! before. The line printed at each change is the app's notice (HvfShareStop.swift).

use super::*;
use crate::agent_console::share_sync::{self, ListingLimitError};

impl ShareState {
    /// The latest guest listing was refused for its size, or failed after files synced: no PUT and no
    /// guest deletion goes out.
    pub(in crate::agent_console) fn listing_held(&self) -> bool {
        self.listing_too_large || self.listing_failed || self.copy_tools_missing
    }

    pub(in crate::agent_console) fn note_copy_tools_missing(&mut self) {
        if !self.copy_tools_missing {
            self.copy_tools_missing = true;
            self.print_pause_line("BVAGENT SHARE paused needs-keepcopy".into());
        }
    }

    /// A guest listing failed (`ERR LSR`) after files synced: the Windows folder was renamed, deleted
    /// or can't be read. A PUT then made the folder again (the agent creates a file's parents), and
    /// the next listing, without the other files, deleted them on the Mac. The share waits for a
    /// listing instead. Or it still fails after the host made the folder, before a first listing
    /// (share_listing_reply.rs). The line ends with the Windows folder, which the app names.
    pub(in crate::agent_console) fn note_listing_failed(&mut self) {
        if !self.listing_failed {
            self.listing_failed = true;
            self.engine.for_pass().note_guest_root_lost();
            self.print_pause_line(format!("BVAGENT SHARE paused windows-folder-unreadable {}", self.guest_dir));
        }
    }

    /// A guest listing refused for its bounds; one refused for its size pauses the share.
    pub(in crate::agent_console) fn note_listing_refused(&mut self, error: ListingLimitError) {
        let (reason, limit) = match error {
            ListingLimitError::TooManyEntries { .. } => {
                ("too-many-entries", share_sync::MAX_LISTING_ENTRIES)
            }
            ListingLimitError::TooManyBytes { .. } => {
                ("too-many-bytes", share_sync::MAX_LISTING_BYTES)
            }
            ListingLimitError::InvalidRow { .. } => return,
        };
        if !self.listing_too_large {
            self.listing_too_large = true;
            self.print_pause_line(format!("BVAGENT SHARE paused {reason} limit={limit}"));
        }
    }

    /// A guest listing is applied: a paused share goes on.
    pub(in crate::agent_console) fn note_listing_applied(&mut self) {
        if self.copy_number.is_some() && !self.engine.applied_listing() {
            self.report_folder_line("listed");
        }
        let too_large = std::mem::take(&mut self.listing_too_large);
        let waiting = std::mem::take(&mut self.copy_tools_missing);
        if std::mem::take(&mut self.listing_failed) || too_large || waiting {
            self.print_pause_line("BVAGENT SHARE resumed".into());
        }
    }

    /// Pause lines printed on this test thread since the previous call.
    #[cfg(test)]
    pub(in crate::agent_console) fn take_pause_lines() -> Vec<String> {
        PAUSE_LINES.with(|lines| std::mem::take(&mut *lines.borrow_mut()))
    }

    fn print_pause_line(&self, line: String) {
        self.report_folder_line(&line);
        #[cfg(test)]
        PAUSE_LINES.with(|lines| lines.borrow_mut().push(line));
    }
}

#[cfg(test)]
thread_local! {
    static PAUSE_LINES: std::cell::RefCell<Vec<String>> = const { std::cell::RefCell::new(Vec::new()) };
}
