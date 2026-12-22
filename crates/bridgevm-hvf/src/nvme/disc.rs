//! The disc drive: a namespace that comes and goes while Windows runs.
//!
//! A change raises the Namespace Attribute Changed event (NVMe 1.4 §5.2),
//! Windows reads the changed-namespace log and looks at its disks again. Each
//! disc gets the other of two NSIDs, so Windows never takes a new disc for the
//! one it knew.

use super::iso_volume::IsoDisk;
use super::*;
use crate::fwcfg::GuestMemoryMut;
use std::io;
use std::path::{Path, PathBuf};

const DISC_NSIDS: [u32; 2] = [11, 12];
/// Identify Controller NN: room for every namespace above.
pub(crate) const MAX_NSID: u32 = DISC_NSIDS[1];

pub(crate) const LOG_PAGE_CHANGED_NAMESPACES: u8 = 0x04;
/// OAES and the Asynchronous Event Configuration feature, bit 8.
pub(crate) const NAMESPACE_ATTRIBUTE_NOTICES: u32 = 1 << 8;
/// Completion DW0: a notice (type 2) about namespace attributes (info 0),
/// cleared by reading the changed-namespace log.
const NAMESPACE_CHANGED_EVENT: u32 = 2 | (LOG_PAGE_CHANGED_NAMESPACES as u32) << 16;

/// The disc drive and the events it raises.
#[derive(Debug, Default)]
pub(crate) struct DiscDrive {
    disc: Option<Disc>,
    last_nsid: u32,
    /// Changed since the guest last read the log.
    changed: Vec<u32>,
    /// The event went out and the log was not read yet.
    reported: bool,
}

#[derive(Debug)]
struct Disc {
    nsid: u32,
    path: PathBuf,
    disk: DiskBackend,
}

impl DiscDrive {
    pub(crate) fn nsid(&self) -> Option<u32> {
        self.disc.as_ref().map(|disc| disc.nsid)
    }

    pub(crate) fn disk(&self, nsid: u32) -> Option<&DiskBackend> {
        let disc = self.disc.as_ref().filter(|disc| disc.nsid == nsid)?;
        Some(&disc.disk)
    }

    pub(crate) fn disk_mut(&mut self, nsid: u32) -> Option<&mut DiskBackend> {
        let disc = self.disc.as_mut().filter(|disc| disc.nsid == nsid)?;
        Some(&mut disc.disk)
    }

    /// A controller reset: the guest looks at every namespace afresh.
    pub(crate) fn forget_changes(&mut self) {
        self.changed.clear();
        self.reported = false;
    }

    /// The changed-namespace log, which reading clears.
    pub(crate) fn take_changed_log(&mut self, keep: bool) -> NvmePage {
        let mut page = [0u8; PAGE_SIZE];
        for (slot, nsid) in page.chunks_exact_mut(4).zip(&self.changed) {
            slot.copy_from_slice(&nsid.to_le_bytes());
        }
        if !keep {
            self.forget_changes();
        }
        page
    }

    /// The disc's NSID and what changed, for a suspend; the disc itself is
    /// inserted again before a resume.
    pub(crate) fn snapshot_state(&self, out: &mut crate::checkpoint::StateWriter) {
        out.write_u32(self.nsid().unwrap_or(0));
        out.write_u32(self.last_nsid);
        out.write_bool(self.reported);
        out.write_u32(self.changed.len() as u32);
        for nsid in &self.changed {
            out.write_u32(*nsid);
        }
    }

    pub(crate) fn restore_state(&mut self, input: &mut crate::checkpoint::StateReader) {
        let nsid = input.read_u32();
        assert_eq!(
            nsid != 0,
            self.disc.is_some(),
            "disc presence mismatch on restore"
        );
        if let Some(disc) = self.disc.as_mut() {
            disc.nsid = nsid;
        }
        self.last_nsid = input.read_u32();
        self.reported = input.read_bool();
        self.changed = (0..input.read_u32()).map(|_| input.read_u32()).collect();
    }
}

impl NvmeController {
    /// Put the disc image at `path` in the drive, in place of any disc there.
    /// On an error the drive is unchanged. The guest hears of it at the next
    /// [`Self::raise_disc_event`].
    pub fn insert_disc(&mut self, path: &Path) -> io::Result<()> {
        let disk = DiskBackend::Iso(IsoDisk::open(path)?);
        self.eject_disc();
        let nsid = if self.disc.last_nsid == DISC_NSIDS[0] {
            DISC_NSIDS[1]
        } else {
            DISC_NSIDS[0]
        };
        self.disc.last_nsid = nsid;
        self.note_changed(nsid);
        self.disc.disc = Some(Disc {
            nsid,
            path: path.to_owned(),
            disk,
        });
        Ok(())
    }

    /// Take the disc out; its path, or `None` for an empty drive.
    pub fn eject_disc(&mut self) -> Option<PathBuf> {
        let disc = self.disc.disc.take()?;
        self.note_changed(disc.nsid);
        Some(disc.path)
    }

    /// The inserted disc image.
    pub fn disc_path(&self) -> Option<&Path> {
        self.disc.disc.as_ref().map(|disc| disc.path.as_path())
    }

    fn note_changed(&mut self, nsid: u32) {
        // A guest that has not enabled the controller finds the disc itself.
        if self.csts & CSTS_RDY_BIT != 0 && !self.disc.changed.contains(&nsid) {
            self.disc.changed.push(nsid);
        }
    }

    /// Complete one waiting Asynchronous Event Request when a disc changed and
    /// the guest asked for such events. Called after every change and drain:
    /// the guest may send its next request only later.
    pub(crate) fn raise_disc_event(
        &mut self,
        mem: &mut dyn GuestMemoryMut,
        completions: &mut Vec<NvmeCompletionEvent>,
    ) {
        if self.disc.changed.is_empty()
            || self.disc.reported
            || self.async_event_config & NAMESPACE_ATTRIBUTE_NOTICES == 0
            || !self.cq_has_space(0)
        {
            return;
        }
        let Some(command_id) = self.async_event_requests.pop() else {
            return;
        };
        let request = SubmissionEntry {
            command_id,
            ..Default::default()
        };
        self.last_feature_result = NAMESPACE_CHANGED_EVENT;
        let (_, event) = self.post_completion(0, 0, &request, SC_SUCCESS, mem);
        self.disc.reported = true;
        completions.extend(event);
    }
}
