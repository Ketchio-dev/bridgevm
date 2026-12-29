//! Session-long root identity; the selected path may initially be a symlink.
//! Root notices describe observed availability transitions, never data authority.
//!
//! Unplugging a drive kills the held descriptor for good, and its device number can go to
//! another volume. The same folder on the same volume (volume UUID, inode, creation time) is
//! then held anew; share_host_scan.rs settles what the drive lost or gained meanwhile.

use super::*;
use std::fs::{File, OpenOptions};
use std::io;
use std::os::fd::AsRawFd;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::Path;

pub(in crate::agent_console) struct ShareRoot {
    directory: Option<File>,
    /// None when the volume has no UUID: such a folder stays blocked once its drive went.
    identity: Option<RootIdentity>,
    /// Held anew after its drive came back; ShareState has not been told yet.
    returned: bool,
    /// A test's stand-in for the dead descriptor of an unplugged drive.
    #[cfg(test)]
    unplugged: bool,
}

#[derive(PartialEq)]
struct RootIdentity {
    volume: [u8; 16],
    inode: u64,
    created: std::time::SystemTime,
}

impl RootIdentity {
    fn of(directory: &File) -> Option<Self> {
        let metadata = directory.metadata().ok()?;
        Some(Self {
            volume: volume_uuid(directory)?,
            inode: metadata.ino(),
            created: metadata.created().ok()?,
        })
    }
}

fn volume_uuid(directory: &File) -> Option<[u8; 16]> {
    // The reply is its own length (u32), then the UUID.
    const REPLY: usize = 4 + 16;
    let mut reply = [0u8; REPLY];
    // SAFETY: an all-zero attrlist is valid; the descriptor and both buffers are live.
    let status = unsafe {
        let mut wanted: libc::attrlist = std::mem::zeroed();
        wanted.bitmapcount = libc::ATTR_BIT_MAP_COUNT;
        wanted.volattr = libc::ATTR_VOL_INFO | libc::ATTR_VOL_UUID;
        libc::fgetattrlist(directory.as_raw_fd(), (&raw mut wanted).cast(), reply.as_mut_ptr().cast(), REPLY, 0)
    };
    let uuid: [u8; 16] = reply[4..].try_into().ok()?;
    let whole = u32::from_ne_bytes(reply[..4].try_into().ok()?) as usize == REPLY;
    (status == 0 && whole && uuid != [0; 16]).then_some(uuid)
}

impl ShareRoot {
    pub(super) fn new(path: &Path) -> Self {
        let mut root = Self {
            directory: None,
            identity: None,
            returned: false,
            #[cfg(test)]
            unplugged: false,
        };
        if let Some(directory) = Self::open(path) {
            root.hold(directory);
        }
        root
    }

    fn hold(&mut self, directory: File) {
        self.identity = RootIdentity::of(&directory);
        self.directory = Some(directory);
        #[cfg(test)]
        {
            self.unplugged = false;
        }
    }

    /// The held folder's metadata; None once its drive went.
    fn held(&self) -> Option<std::fs::Metadata> {
        #[cfg(test)]
        if self.unplugged {
            return None;
        }
        self.directory.as_ref()?.metadata().ok()
    }

    pub(super) fn matches(&mut self, path: &Path) -> bool {
        let Some(current) = Self::open(path) else {
            return false;
        };
        if self.directory.is_none() {
            self.hold(current);
            return true;
        }
        if self.held().is_some() {
            return self.still_holds(&current);
        }
        if self.identity.is_none() || self.identity != RootIdentity::of(&current) {
            return false;
        }
        self.hold(current);
        self.returned = true;
        true
    }

    fn still_holds(&self, current: &File) -> bool {
        let (Some(expected), Ok(actual)) = (self.held(), current.metadata()) else {
            return false;
        };
        expected.dev() == actual.dev() && expected.ino() == actual.ino()
    }

    fn open(path: &Path) -> Option<File> {
        // Follow the explicitly selected root, but hold its target for this session.
        OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_DIRECTORY | libc::O_CLOEXEC)
            .open(path)
            .ok()
    }

    /// Verified duplicates retain the selected target across later path replacement.
    pub(in crate::agent_console) fn checked_clone(&mut self, path: &Path) -> io::Result<File> {
        let refused = || io::Error::from(io::ErrorKind::WouldBlock);
        if !self.matches(path) {
            return Err(refused());
        }
        let directory = self.directory.as_ref().ok_or_else(refused)?;
        let metadata = directory.metadata().map_err(|_| refused())?;
        if !metadata.is_dir() || metadata.nlink() == 0 {
            return Err(refused());
        }
        directory.try_clone().map_err(|_| refused())
    }
}

impl ShareState {
    /// Guest-originated destinations begin at a verified, held root descriptor.
    pub(in crate::agent_console) fn checked_root(&mut self) -> io::Result<File> {
        let root = self.root.checked_clone(&self.host_dir);
        self.note_root_returned();
        root
    }

    pub(in crate::agent_console) fn root_matches(&mut self) -> bool {
        let matches = self.root.matches(&self.host_dir);
        self.note_root_returned();
        if !matches {
            self.engine.note_host_away();
            self.report_root_state(true);
        }
        matches
    }

    /// After a walk: the folder it began in is still held. A drive that went and came back during
    /// the walk fails this, and the next scan walks it again.
    pub(in crate::agent_console) fn root_held_through_walk(&self) -> bool {
        ShareRoot::open(&self.host_dir).is_some_and(|current| self.root.still_holds(&current))
    }

    /// Nothing planned or watched before the drive went holds for the one that came back.
    fn note_root_returned(&mut self) {
        if !std::mem::take(&mut self.root.returned) {
            return;
        }
        println!("BVAGENT SHARE root-returned");
        self.host_actions.clear();
        self.forget_host_walk();
        // The stream watched the old mount.
        if !matches!(self.host_watch, HostWatch::Off) {
            self.host_watch = HostWatch::Pending;
        }
        self.root_returned = true;
        // Also when no scan noticed that it was away.
        self.engine.note_host_away();
    }

    /// The shared folder's drive is unplugged: its descriptor is dead from here on.
    #[cfg(test)]
    pub(in crate::agent_console) fn unplug_root(&mut self) {
        self.root.unplugged = true;
    }

    /// The folder was held on another volume, or (None) on one without a UUID.
    #[cfg(test)]
    pub(in crate::agent_console) fn set_root_volume(&mut self, volume: Option<[u8; 16]>) {
        match volume {
            Some(volume) => self.root.identity.as_mut().unwrap().volume = volume,
            None => self.root.identity = None,
        }
    }

    /// The last word on the root was `blocked`.
    pub(in crate::agent_console) fn root_blocked(&self) -> bool {
        self.root_blocked
    }

    /// Prints only a changed state; repeated checks add no log line.
    pub(in crate::agent_console) fn report_root_state(&mut self, blocked: bool) {
        if let Some(line) = root_state_transition(&mut self.root_blocked, blocked) {
            #[cfg(test)]
            NOTICES.with(|notices| notices.borrow_mut().push(line));
            self.report_folder_line(line);
        }
    }

    pub(super) fn report_folder_line(&self, line: &str) {
        if let Some(number) = self.copy_number {
            println!("BVAGENT COPYFOLDER {number} {}", line.trim_start_matches("BVAGENT SHARE "));
        } else {
            println!("{line}");
        }
    }

    /// Notices printed on this test thread since the previous call.
    #[cfg(test)]
    pub(in crate::agent_console) fn take_root_notices() -> Vec<&'static str> {
        NOTICES.with(|notices| std::mem::take(&mut *notices.borrow_mut()))
    }
}

#[cfg(test)]
thread_local! {
    static NOTICES: std::cell::RefCell<Vec<&'static str>> = const { std::cell::RefCell::new(Vec::new()) };
}

fn root_state_transition(was_blocked: &mut bool, blocked: bool) -> Option<&'static str> {
    if *was_blocked == blocked {
        return None;
    }
    *was_blocked = blocked;
    Some(if blocked {
        "BVAGENT SHARE root-state blocked"
    } else {
        "BVAGENT SHARE root-state ready"
    })
}

#[cfg(test)]
mod tests {
    //! Exact root-state lines: initial readiness is silent and only changes print.

    use super::root_state_transition;

    #[test]
    fn root_state_lines_print_only_changes_across_two_cycles() {
        let mut blocked = false;
        assert_eq!(root_state_transition(&mut blocked, false), None);
        for _ in 0..2 {
            assert_eq!(
                root_state_transition(&mut blocked, true),
                Some("BVAGENT SHARE root-state blocked")
            );
            assert!(blocked);
            assert_eq!(root_state_transition(&mut blocked, true), None);
            assert_eq!(
                root_state_transition(&mut blocked, false),
                Some("BVAGENT SHARE root-state ready")
            );
            assert!(!blocked);
            assert_eq!(root_state_transition(&mut blocked, false), None);
        }
    }
}
