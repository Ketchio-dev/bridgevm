//! FUSE requests (the kernel's `include/uapi/linux/fuse.h` protocol, 7.31)
//! answered from one Mac folder, read-only.
//!
//! Linux's root writes every request. A node is a path below the folder, built
//! only from names Linux looked up one at a time, each a single component, and
//! every use opens it from the folder's descriptor with no symbolic link
//! allowed anywhere in it. So no request reaches outside by name, whatever the
//! Mac or Linux changes meanwhile. What is already open, the folder itself
//! included, stays readable if the Mac moves it. Symbolic links are Linux's to
//! follow, on its side.

use crate::checkpoint::{StateReader, StateWriter};
use std::collections::HashMap;
use std::ffi::{CStr, CString};
use std::fs::File;
use std::io;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::os::unix::fs::FileExt;
use std::path::PathBuf;

const IN_HEADER: usize = 40;
const OUT_HEADER: usize = 16;
const ROOT: u64 = 1;
/// A read is at most `MAX_PAGES` 4 KiB pages.
const MAX_PAGES: u16 = 256;
const MAX_READ: usize = MAX_PAGES as usize * 4096;
/// Linux hears of no change on the Mac, so it asks again after this.
const VALID_SECONDS: u64 = 1;
/// Handles Linux may hold; the Mac limits this process's open files.
const MAX_HANDLES: usize = 1024;
/// What the names Linux knows may take: some two million files. Linux's root
/// could otherwise fill the Mac's memory: `a` and `A` are one file here.
const MAX_NAME_BYTES: usize = 512 * 1024 * 1024;
/// What the listings Linux has open may take.
const MAX_LIST_BYTES: usize = 128 * 1024 * 1024;
/// A name's own memory beside its bytes, roughly.
const NAME_COST: usize = 128;

const FUSE_ASYNC_READ: u32 = 1 << 0;
const FUSE_AUTO_INVAL_DATA: u32 = 1 << 12;
const FUSE_PARALLEL_DIROPS: u32 = 1 << 18;
const FUSE_MAX_PAGES: u32 = 1 << 22;

/// Linux's numbers where macOS has others.
const LINUX_ENOSYS: i32 = 38;
const LINUX_ELOOP: i32 = 40;
const LINUX_ENAMETOOLONG: i32 = 36;
const LINUX_ESTALE: i32 = 116;

type Reply = Result<Vec<u8>, i32>;

/// Device and inode: another file at the same path is another file.
type Identity = (libc::dev_t, u64);

#[derive(Debug)]
struct Node {
    path: CString,
    file: Identity,
    lookups: u64,
}

#[derive(Debug)]
enum Handle {
    /// Of a node. `None`: gone when the VM continued after a suspend.
    File(u64, Option<File>),
    /// The listing as it was when Linux opened the folder. `None` after a
    /// suspend: a new one could miss or repeat what Linux has not read yet.
    Folder(Option<Vec<Entry>>),
}

#[derive(Debug)]
struct Entry {
    name: Vec<u8>,
    inode: u64,
    kind: u32,
}

#[derive(Debug)]
pub(super) struct FolderServer {
    folder: PathBuf,
    /// `None` while the folder is missing (an unplugged drive). Linux can mount it
    /// and gets errors in it until it is there, not an empty folder, which a
    /// sync could take for deleted files.
    root: Option<OwnedFd>,
    /// What the app was told last.
    ready: Option<bool>,
    nodes: HashMap<u64, Node>,
    ids: HashMap<CString, u64>,
    name_bytes: usize,
    handles: HashMap<u64, Handle>,
    list_bytes: usize,
    next: u64,
}

impl FolderServer {
    pub fn new(folder: PathBuf) -> Self {
        let mut server = Self {
            folder,
            root: None,
            ready: None,
            nodes: HashMap::new(),
            ids: HashMap::new(),
            name_bytes: 0,
            handles: HashMap::new(),
            list_bytes: 0,
            next: ROOT + 1,
        };
        server.reset();
        server
    }

    /// Open what is at the folder's path now: a drive may have come or gone, or
    /// the folder been made again.
    fn open_root(&mut self) {
        let folder = File::open(&self.folder).ok();
        let folder = folder.filter(|file| file.metadata().is_ok_and(|file| file.is_dir()));
        self.root = folder.map(OwnedFd::from);
        let ready = self.root.is_some();
        if self.ready.replace(ready) != Some(ready) {
            let state = if ready { "ready" } else { "blocked" };
            println!("BVAGENT SHARE root-state {state}");
        }
    }

    /// Linux starts again, with no nodes or handles. Reopen the root lazily:
    /// the first request after INIT can be LOOKUP, not GETATTR or OPENDIR.
    pub fn reset(&mut self) {
        self.root = None;
        if self.has_stale_files() {
            println!("BVAGENT SHARE open-files closed");
        }
        self.handles.clear();
        self.list_bytes = 0;
        self.ids.clear();
        self.nodes.clear();
        self.name_bytes = 0;
        let path = CString::from(c".");
        let root = Node {
            path,
            file: (0, 0),
            lookups: 1,
        };
        self.nodes.insert(ROOT, root);
    }

    /// The whole reply, or `None` where Linux expects none. `room` is what
    /// Linux gave for it.
    pub fn answer(&mut self, request: &[u8], room: usize) -> Option<Vec<u8>> {
        let opcode = u32_at(request, 4)?;
        let unique = u64_at(request, 8)?;
        let node = u64_at(request, 16)?;
        let args = request.get(IN_HEADER..)?;
        let reply = match opcode {
            2 => {
                self.forget(node, u64_at(args, 0)?);
                return None;
            }
            42 => {
                for one in args.get(8..)?.chunks_exact(16) {
                    self.forget(u64_at(one, 0)?, u64_at(one, 8)?);
                }
                return None;
            }
            _ => self.reply(opcode, node, args, room.saturating_sub(OUT_HEADER)),
        };
        let (error, body) = match reply {
            Ok(body) if OUT_HEADER + body.len() <= room => (0, body),
            Ok(_) => (-libc::EINVAL, Vec::new()),
            Err(error) => (-error, Vec::new()),
        };
        let mut out = Vec::with_capacity(OUT_HEADER + body.len());
        out.extend_from_slice(&((OUT_HEADER + body.len()) as u32).to_le_bytes());
        out.extend_from_slice(&error.to_le_bytes());
        out.extend_from_slice(&unique.to_le_bytes());
        out.extend_from_slice(&body);
        Some(out)
    }

    fn reply(&mut self, opcode: u32, node: u64, args: &[u8], room: usize) -> Reply {
        // INIT and DESTROY start over, and do not wait for the folder: the
        // firmware sends them too, and would not start Linux meanwhile.
        if matches!(opcode, 26 | 38) {
            self.reset();
            return if opcode == 26 {
                init(args)
            } else {
                Ok(Vec::new())
            };
        }
        if self.root.is_none() || node == ROOT && matches!(opcode, 3 | 27) {
            self.open_root();
        }
        match opcode {
            1 => self.lookup(node, args),
            3 => {
                let mut out = words64(&[VALID_SECONDS, 0]);
                attributes(&self.stat(node)?, &mut out);
                Ok(out)
            }
            5 => self.read_link(node),
            14 => self.open_file(node, args),
            15 => self.read(args, room),
            17 => self.space(),
            18 | 29 => {
                let closed = self.handles.remove(&u64_at(args, 0).ok_or(libc::EINVAL)?);
                match closed {
                    Some(Handle::Folder(Some(entries))) => {
                        self.list_bytes -= listing_cost(&entries);
                    }
                    Some(Handle::File(_, None)) if !self.has_stale_files() => {
                        println!("BVAGENT SHARE open-files closed");
                    }
                    _ => {}
                }
                Ok(Vec::new())
            }
            25 => Ok(Vec::new()),
            27 => self.open_folder(node),
            28 => self.list(args, room),
            // SETATTR, SYMLINK, MKNOD, MKDIR, UNLINK, RMDIR, RENAME, LINK,
            // WRITE, SETXATTR, REMOVEXATTR, CREATE, FALLOCATE, RENAME2.
            4 | 6 | 8..=13 | 16 | 21 | 24 | 35 | 43 | 45 => Err(libc::EROFS),
            _ => Err(LINUX_ENOSYS),
        }
    }

    fn path(&self, node: u64) -> Result<&CStr, i32> {
        self.nodes
            .get(&node)
            .map(|node| node.path.as_c_str())
            .ok_or(libc::ENOENT)
    }

    fn root(&self) -> Result<i32, i32> {
        self.root.as_ref().map(OwnedFd::as_raw_fd).ok_or(libc::EIO)
    }

    fn stat(&self, node: u64) -> Result<libc::stat, i32> {
        if node == ROOT && self.root.is_none() {
            // SAFETY: a plain C struct may be all zero.
            let mut empty: libc::stat = unsafe { std::mem::zeroed() };
            empty.st_mode = libc::S_IFDIR;
            empty.st_nlink = 2;
            return Ok(empty);
        }
        let known = self.nodes.get(&node).ok_or(libc::ENOENT)?;
        let found = self.stat_path(&known.path);
        if found.is_ok_and(|stat| node == ROOT || identity(&stat) == known.file) {
            return found;
        }
        // Replaced or deleted on the Mac: while Linux has it open it lives on.
        let open = self.handles.values().find_map(|handle| match handle {
            Handle::File(id, Some(file)) if *id == node => Some(file),
            _ => None,
        });
        open.map_or(Err(found.err().unwrap_or(LINUX_ESTALE)), |file| {
            stat_open(file.as_raw_fd())
        })
    }

    fn stat_path(&self, path: &CStr) -> Result<libc::stat, i32> {
        // SAFETY: `path` is NUL-terminated and `stat` is a live local; a plain
        // C struct may be all zero.
        unsafe {
            let mut stat = std::mem::zeroed();
            let root = self.root()?;
            // AT_SYMLINK_NOFOLLOW_ANY refuses a path that ends in a link too,
            // so a link itself is looked at through its folder.
            let opened = self.open_parent(path)?;
            let (at, name) = match &opened {
                Some((parent, name)) => (parent.as_raw_fd(), name.as_ptr()),
                None => (root, path.as_ptr()),
            };
            check(libc::fstatat(
                at,
                name,
                &mut stat,
                libc::AT_SYMLINK_NOFOLLOW,
            ))?;
            if !matches!(
                stat.st_mode & libc::S_IFMT,
                libc::S_IFREG | libc::S_IFDIR | libc::S_IFLNK
            ) {
                return Err(libc::ENOENT);
            }
            Ok(stat)
        }
    }

    /// The folder `path` is in, and its name there; `None` for the root.
    fn open_parent(&self, path: &CStr) -> Result<Option<(OwnedFd, CString)>, i32> {
        let bytes = path.to_bytes();
        if bytes == b"." {
            return Ok(None);
        }
        let (parent, name) = match bytes.iter().rposition(|byte| *byte == b'/') {
            Some(at) => (&bytes[..at], &bytes[at + 1..]),
            None => (&b"."[..], bytes),
        };
        let cut = |bytes: &[u8]| CString::new(bytes).map_err(|_| libc::EINVAL);
        Ok(Some((
            self.open_path(&cut(parent)?, libc::O_DIRECTORY)?,
            cut(name)?,
        )))
    }

    fn open_path(&self, path: &CStr, flags: i32) -> Result<OwnedFd, i32> {
        // O_NONBLOCK: a FIFO put there meanwhile must not hold up the VM.
        let flags = flags | libc::O_RDONLY | libc::O_CLOEXEC | libc::O_NONBLOCK | O_NOFOLLOW_ANY;
        // SAFETY: `path` is NUL-terminated; a success hands over the fd.
        unsafe {
            let fd = check(libc::openat(self.root()?, path.as_ptr(), flags))?;
            Ok(OwnedFd::from_raw_fd(fd))
        }
    }

    /// Open the file or folder Linux knows as `node`, not another one that is at
    /// its path now.
    fn open_node(&self, node: u64, flags: i32) -> Result<OwnedFd, i32> {
        let known = self.nodes.get(&node).ok_or(libc::ENOENT)?;
        let opened = self.open_path(&known.path, flags)?;
        if node != ROOT && identity(&stat_open(opened.as_raw_fd())?) != known.file {
            return Err(LINUX_ESTALE);
        }
        Ok(opened)
    }

    fn lookup(&mut self, parent: u64, args: &[u8]) -> Reply {
        let name = CStr::from_bytes_until_nul(args).map_err(|_| libc::EINVAL)?;
        let name = name.to_bytes();
        if name.is_empty() || name == b"." || name == b".." || name.contains(&b'/') {
            return Err(libc::EINVAL);
        }
        let mut path = match self.path(parent)?.to_bytes() {
            b"." => Vec::new(),
            parent => [parent, b"/"].concat(),
        };
        path.extend_from_slice(name);
        let path = CString::new(path).map_err(|_| libc::EINVAL)?;
        let stat = self.stat_path(&path)?;
        let file = identity(&stat);
        let known = self.ids.get(&path).copied();
        let id = match known.filter(|id| self.nodes[id].file == file) {
            Some(id) => id,
            None => {
                if self.name_bytes >= MAX_NAME_BYTES {
                    return Err(libc::ENOMEM);
                }
                self.add_node(self.next, path, file, 0);
                self.next += 1;
                self.next - 1
            }
        };
        if let Some(node) = self.nodes.get_mut(&id) {
            node.lookups += 1;
        }
        let mut out = words64(&[id, 0, VALID_SECONDS, VALID_SECONDS, 0]);
        attributes(&stat, &mut out);
        Ok(out)
    }

    fn add_node(&mut self, id: u64, path: CString, file: Identity, lookups: u64) {
        self.name_bytes += name_cost(&path);
        // The path is the newest node's.
        let newest = self.ids.entry(path.clone()).or_insert(id);
        *newest = id.max(*newest);
        let node = Node {
            path,
            file,
            lookups,
        };
        self.nodes.insert(id, node);
    }

    fn forget(&mut self, id: u64, lookups: u64) {
        if id == ROOT {
            return;
        }
        if let Some(node) = self.nodes.get_mut(&id) {
            node.lookups = node.lookups.saturating_sub(lookups);
            if node.lookups == 0 {
                self.name_bytes -= name_cost(&node.path);
                if self.ids.get(&node.path) == Some(&id) {
                    self.ids.remove(&node.path);
                }
                self.nodes.remove(&id);
            }
        }
    }

    fn read_link(&self, node: u64) -> Reply {
        let path = self.path(node)?;
        let (parent, name) = self.open_parent(path)?.ok_or(libc::EINVAL)?;
        let mut target = vec![0u8; libc::PATH_MAX as usize];
        // SAFETY: the buffer and its length belong together.
        let len = unsafe {
            libc::readlinkat(
                parent.as_raw_fd(),
                name.as_ptr(),
                target.as_mut_ptr().cast(),
                target.len(),
            )
        };
        target.truncate(check(len as i32)? as usize);
        Ok(target)
    }

    fn keep(&mut self, handle: Handle) -> Reply {
        if self.handles.len() >= MAX_HANDLES {
            return Err(libc::EMFILE);
        }
        let id = self.next;
        self.next += 1;
        self.handles.insert(id, handle);
        Ok(words64(&[id, 0]))
    }

    fn open_file(&mut self, node: u64, args: &[u8]) -> Reply {
        if u32_at(args, 0).ok_or(libc::EINVAL)? & 3 != 0 {
            return Err(libc::EROFS);
        }
        let file = self.open_regular(node)?;
        self.keep(Handle::File(node, Some(file)))
    }

    fn open_regular(&self, node: u64) -> Result<File, i32> {
        let file = File::from(self.open_node(node, 0)?);
        if !file.metadata().map_err(|error| linux(&error))?.is_file() {
            return Err(libc::EINVAL);
        }
        Ok(file)
    }

    fn read(&self, args: &[u8], room: usize) -> Reply {
        let (Some(handle), Some(offset), Some(size)) =
            (u64_at(args, 0), u64_at(args, 8), u32_at(args, 16))
        else {
            return Err(libc::EINVAL);
        };
        let Some(Handle::File(_, file)) = self.handles.get(&handle) else {
            return Err(libc::EBADF);
        };
        let file = file.as_ref().ok_or(LINUX_ESTALE)?;
        let mut data = vec![0; (size as usize).min(room).min(MAX_READ)];
        let mut len = 0;
        while len < data.len() {
            match file.read_at(&mut data[len..], offset.saturating_add(len as u64)) {
                Ok(0) => break,
                Ok(read) => len += read,
                Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
                Err(error) => return Err(linux(&error)),
            }
        }
        data.truncate(len);
        Ok(data)
    }

    fn open_folder(&mut self, node: u64) -> Reply {
        let entries = self.entries(node)?;
        let cost = listing_cost(&entries);
        let kept = self.keep(Handle::Folder(Some(entries)))?;
        self.list_bytes += cost;
        Ok(kept)
    }

    fn entries(&self, node: u64) -> Result<Vec<Entry>, i32> {
        let room = MAX_LIST_BYTES.saturating_sub(self.list_bytes);
        entries(self.open_node(node, libc::O_DIRECTORY)?, room)
    }

    /// For a suspend, with no request under way.
    pub fn save(&self) -> Vec<u8> {
        let mut out = StateWriter::new();
        out.write_u32(1);
        out.write_u64(self.next);
        out.write_u32(self.device() as u32);
        out.write_u32(self.nodes.len() as u32);
        for (id, node) in &self.nodes {
            out.write_u64(*id);
            out.write_u64(node.lookups);
            out.write_u32(node.file.0 as u32);
            out.write_u64(node.file.1);
            out.write_blob(node.path.to_bytes());
        }
        out.write_u32(self.handles.len() as u32);
        for (id, handle) in &self.handles {
            out.write_u64(*id);
            out.write_u64(match handle {
                Handle::File(node, _) => *node,
                Handle::Folder(_) => 0,
            });
        }
        out.into_inner()
    }

    /// The number macOS gives the folder's drive until it is unplugged or the
    /// Mac restarts.
    fn device(&self) -> libc::dev_t {
        let root = self.root().and_then(stat_open);
        root.map_or(0, |root| root.st_dev)
    }

    /// Open again the files Linux had open. The Mac may have changed any of
    /// them, so each is opened as carefully as the first time.
    pub fn restore(&mut self, state: &[u8]) {
        let mut input = StateReader::new(state);
        assert_eq!(input.read_u32(), 1, "unsupported shared folder snapshot");
        self.reset();
        self.open_root();
        self.nodes.clear();
        self.next = input.read_u64();
        let (before, now) = (input.read_u32() as libc::dev_t, self.device());
        for _ in 0..input.read_u32() {
            let (id, lookups) = (input.read_u64(), input.read_u64());
            let (device, inode) = (input.read_u32() as libc::dev_t, input.read_u64());
            let device = if device == before { now } else { device };
            let path = CString::new(input.read_blob()).expect("a path in a snapshot");
            self.add_node(id, path, (device, inode), lookups);
        }
        for _ in 0..input.read_u32() {
            let handle = match (input.read_u64(), input.read_u64()) {
                (id, 0) => (id, Handle::Folder(None)),
                (id, node) => (id, Handle::File(node, self.open_regular(node).ok())),
            };
            self.handles.insert(handle.0, handle.1);
        }
        input.finish();
        if self.has_stale_files() {
            println!("BVAGENT SHARE open-files stale");
        }
    }

    // A reconnected root does not repair file handles that failed to reopen at resume.
    pub(super) fn has_stale_files(&self) -> bool {
        self.handles
            .values()
            .any(|h| matches!(h, Handle::File(_, None)))
    }

    fn list(&self, args: &[u8], room: usize) -> Reply {
        let (Some(handle), Some(offset), Some(size)) =
            (u64_at(args, 0), u64_at(args, 8), u32_at(args, 16))
        else {
            return Err(libc::EINVAL);
        };
        let Some(Handle::Folder(entries)) = self.handles.get(&handle) else {
            return Err(libc::EBADF);
        };
        let entries = entries.as_ref().ok_or(LINUX_ESTALE)?;
        let room = room.min(size as usize);
        let mut out = Vec::new();
        for (index, entry) in entries
            .iter()
            .enumerate()
            .skip(offset.min(usize::MAX as u64) as usize)
        {
            if out.len() + (24 + entry.name.len()).next_multiple_of(8) > room {
                break;
            }
            out.extend(words64(&[entry.inode, index as u64 + 1]));
            out.extend_from_slice(&(entry.name.len() as u32).to_le_bytes());
            out.extend_from_slice(&entry.kind.to_le_bytes());
            out.extend_from_slice(&entry.name);
            out.resize(out.len().next_multiple_of(8), 0);
        }
        Ok(out)
    }

    fn space(&self) -> Reply {
        // SAFETY: a plain C struct, filled by the call.
        let stat = unsafe {
            let mut stat: libc::statvfs = std::mem::zeroed();
            if let Ok(root) = self.root() {
                check(libc::fstatvfs(root, &mut stat))?;
            }
            stat
        };
        let (total, free, usable) = (
            stat.f_blocks.into(),
            stat.f_bfree.into(),
            stat.f_bavail.into(),
        );
        let mut out = words64(&[
            total,
            free,
            usable,
            stat.f_files.into(),
            stat.f_ffree.into(),
        ]);
        let block = stat.f_frsize as u32;
        for word in [block, 255, block, 0, 0, 0, 0, 0, 0, 0] {
            out.extend_from_slice(&word.to_le_bytes());
        }
        Ok(out)
    }
}

fn init(args: &[u8]) -> Reply {
    let (Some(major), Some(readahead), Some(offered)) =
        (u32_at(args, 0), u32_at(args, 8), u32_at(args, 12))
    else {
        return Err(libc::EINVAL);
    };
    if major != 7 {
        return Err(libc::EPROTO);
    }
    let flags =
        offered & (FUSE_ASYNC_READ | FUSE_AUTO_INVAL_DATA | FUSE_PARALLEL_DIROPS | FUSE_MAX_PAGES);
    let mut out = Vec::new();
    // max_write is never used, but Linux wants at least a page.
    for word in [
        7,
        31,
        readahead,
        flags,
        0,
        4096,
        1,
        u32::from(MAX_PAGES),
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
    ] {
        out.extend_from_slice(&word.to_le_bytes());
    }
    Ok(out)
}

/// struct fuse_attr. Everything belongs to root and anyone in Linux may read
/// it: the Mac's owners and modes mean nothing there.
fn attributes(stat: &libc::stat, out: &mut Vec<u8>) {
    let mode = match stat.st_mode & libc::S_IFMT {
        libc::S_IFDIR => 0o040_555,
        libc::S_IFLNK => 0o120_777,
        _ if stat.st_mode & 0o100 != 0 => 0o100_555,
        _ => 0o100_444,
    };
    out.extend(words64(&[
        stat.st_ino,
        stat.st_size as u64,
        stat.st_blocks as u64,
        stat.st_atime as u64,
        stat.st_mtime as u64,
        stat.st_ctime as u64,
    ]));
    for word in [
        stat.st_atime_nsec as u32,
        stat.st_mtime_nsec as u32,
        stat.st_ctime_nsec as u32,
        mode,
        stat.st_nlink as u32,
        0,
        0,
        0,
        4096,
        0,
    ] {
        out.extend_from_slice(&word.to_le_bytes());
    }
}

fn identity(stat: &libc::stat) -> Identity {
    (stat.st_dev, stat.st_ino)
}

fn stat_open(fd: i32) -> Result<libc::stat, i32> {
    // SAFETY: a plain C struct, filled by the call.
    unsafe {
        let mut stat = std::mem::zeroed();
        check(libc::fstat(fd, &mut stat))?;
        Ok(stat)
    }
}

fn name_cost(path: &CStr) -> usize {
    2 * path.count_bytes() + NAME_COST
}

fn listing_cost(entries: &[Entry]) -> usize {
    entries
        .iter()
        .map(|entry| entry.name.len() + NAME_COST)
        .sum()
}

/// At most `room` bytes of them, by `listing_cost`.
fn entries(folder: OwnedFd, mut room: usize) -> Result<Vec<Entry>, i32> {
    use std::os::fd::IntoRawFd;
    let mut entries = Vec::new();
    // SAFETY: fdopendir takes the fd over and closedir ends it; each dirent is
    // read before the next readdir call.
    unsafe {
        let dir = libc::fdopendir(folder.into_raw_fd());
        if dir.is_null() {
            return Err(linux(&io::Error::last_os_error()));
        }
        let result = loop {
            // NULL is the end, or an error: a drive pulled out meanwhile.
            *errno() = 0;
            let Some(entry) = libc::readdir(dir).as_ref() else {
                break match *errno() {
                    0 => Ok(entries),
                    _ => Err(linux(&io::Error::last_os_error())),
                };
            };
            let name = CStr::from_ptr(entry.d_name.as_ptr()).to_bytes();
            // Numbered alike in Linux; some drives leave it unknown. The rest
            // (FIFOs, sockets, devices) are not shared.
            let shared = matches!(
                entry.d_type,
                libc::DT_REG | libc::DT_DIR | libc::DT_LNK | libc::DT_UNKNOWN
            );
            if !shared || name == b"." || name == b".." {
                continue;
            }
            let Some(left) = room.checked_sub(name.len() + NAME_COST) else {
                break Err(libc::ENOMEM);
            };
            room = left;
            entries.push(Entry {
                name: name.to_vec(),
                inode: entry.d_ino,
                kind: entry.d_type.into(),
            });
        };
        libc::closedir(dir);
        result
    }
}

fn check(result: i32) -> Result<i32, i32> {
    if result < 0 {
        return Err(linux(&io::Error::last_os_error()));
    }
    Ok(result)
}

/// The errors above 34 have other numbers in Linux.
fn linux(error: &io::Error) -> i32 {
    match error.raw_os_error() {
        Some(libc::ELOOP) => LINUX_ELOOP,
        Some(libc::ENAMETOOLONG) => LINUX_ENAMETOOLONG,
        Some(code) if code <= 34 => code,
        _ => libc::EIO,
    }
}

fn words64(words: &[u64]) -> Vec<u8> {
    words.iter().flat_map(|word| word.to_le_bytes()).collect()
}

fn u32_at(bytes: &[u8], at: usize) -> Option<u32> {
    Some(u32::from_le_bytes(bytes.get(at..at + 4)?.try_into().ok()?))
}

fn u64_at(bytes: &[u8], at: usize) -> Option<u64> {
    Some(u64::from_le_bytes(bytes.get(at..at + 8)?.try_into().ok()?))
}

// CI also builds this library on Linux, where no VM runs.
#[cfg(not(target_os = "macos"))]
use libc::{__errno_location as errno, O_NOFOLLOW as O_NOFOLLOW_ANY};
#[cfg(target_os = "macos")]
use libc::{__error as errno, O_NOFOLLOW_ANY};
