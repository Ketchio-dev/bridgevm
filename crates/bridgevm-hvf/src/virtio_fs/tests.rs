//! Requests as Linux writes them, against a folder on this Mac.

use super::server::FolderServer;
use super::*;
use std::os::unix::fs::symlink;

struct Linux {
    server: FolderServer,
    dir: std::path::PathBuf,
}

impl Drop for Linux {
    fn drop(&mut self) {
        std::fs::remove_dir_all(&self.dir).unwrap();
    }
}

impl Linux {
    fn new(name: &str) -> Self {
        let dir = std::env::temp_dir().join(format!("bridgevm-fs-{}-{name}", std::process::id()));
        std::fs::create_dir_all(dir.join("shared/sub")).unwrap();
        std::fs::write(dir.join("shared/sub/hello"), "hello from the Mac").unwrap();
        std::fs::write(dir.join("secret"), "not shared").unwrap();
        let server = FolderServer::new(dir.join("shared"));
        Self { server, dir }
    }

    fn ask(&mut self, opcode: u32, node: u64, args: &[u8]) -> Result<Vec<u8>, i32> {
        let mut request = vec![0; 40];
        request[4..8].copy_from_slice(&opcode.to_le_bytes());
        request[16..24].copy_from_slice(&node.to_le_bytes());
        request.extend_from_slice(args);
        let reply = self.server.answer(&request, 8192).unwrap();
        match i32::from_le_bytes(reply[4..8].try_into().unwrap()) {
            0 => Ok(reply[16..].to_vec()),
            error => Err(-error),
        }
    }

    fn look(&mut self, node: u64, name: &str) -> Result<u64, i32> {
        let reply = self.ask(1, node, format!("{name}\0").as_bytes())?;
        assert_eq!(reply.len(), 128);
        Ok(first(&reply))
    }

    fn read(&mut self, node: u64) -> Result<Vec<u8>, i32> {
        let handle = first(&self.ask(14, node, &[0; 8])?);
        self.ask(15, node, &at(handle, 0))
    }
}

fn first(reply: &[u8]) -> u64 {
    u64::from_le_bytes(reply[..8].try_into().unwrap())
}

fn at(handle: u64, offset: u64) -> Vec<u8> {
    let mut args = [handle.to_le_bytes(), offset.to_le_bytes()].concat();
    args.extend_from_slice(&4096u64.to_le_bytes());
    args.resize(40, 0);
    args
}

#[test]
fn linux_lists_and_reads_the_folder_and_writes_nothing() {
    let mut linux = Linux::new("read");
    let sub = linux.look(1, "sub").unwrap();
    let file = linux.look(sub, "hello").unwrap();
    assert_eq!(linux.read(file).unwrap(), b"hello from the Mac");
    assert_eq!(linux.ask(3, file, &[0; 16]).unwrap().len(), 104);

    let handle = first(&linux.ask(27, sub, &[0; 8]).unwrap());
    let list = linux.ask(28, sub, &at(handle, 0)).unwrap();
    assert_eq!(list.len(), 32, "hello, without . and ..");
    assert_eq!(&list[24..29], b"hello");
    assert!(linux.ask(28, sub, &at(handle, 3)).unwrap().is_empty());

    assert_eq!(linux.ask(14, file, &1u64.to_le_bytes()), Err(libc::EROFS));
    assert_eq!(linux.ask(10, sub, b"hello\0"), Err(libc::EROFS));
    assert_eq!(linux.ask(22, file, &[0; 8]), Err(38));
}

#[test]
fn no_name_link_or_later_change_leads_outside() {
    let mut linux = Linux::new("outside");
    let shared = linux.dir.join("shared");
    for name in ["..", ".", "", "sub/hello", "../secret"] {
        assert_eq!(linux.look(1, name), Err(libc::EINVAL), "{name}");
    }
    symlink("../secret", shared.join("file-link")).unwrap();
    symlink("..", shared.join("folder-link")).unwrap();
    let link = linux.look(1, "file-link").unwrap();
    assert_eq!(linux.ask(5, link, &[]).unwrap(), b"../secret");
    assert_eq!(linux.read(link), Err(40));
    let link = linux.look(1, "folder-link").unwrap();
    assert_eq!(linux.look(link, "secret"), Err(40));
    assert_eq!(linux.ask(27, link, &[0; 8]), Err(40));

    // A folder Linux knows becomes a link to the outside.
    let sub = linux.look(1, "sub").unwrap();
    std::fs::rename(shared.join("sub"), shared.join("moved")).unwrap();
    symlink("..", shared.join("sub")).unwrap();
    assert_eq!(linux.look(sub, "secret"), Err(40));

    // Short, unknown and stale requests.
    assert!(linux.server.answer(&[0; 39], 8192).is_none());
    assert_eq!(linux.ask(15, 1, &[0; 3]), Err(libc::EINVAL));
    assert_eq!(linux.ask(15, 1, &at(99, 0)), Err(libc::EBADF));
    assert_eq!(linux.ask(3, 99, &[]), Err(libc::ENOENT));
}

struct Ram(Vec<u8>);

impl GuestMemoryMut for Ram {
    fn write_bytes(&mut self, gpa: u64, data: &[u8]) -> bool {
        self.0[gpa as usize..][..data.len()].copy_from_slice(data);
        true
    }
    fn read_bytes(&self, gpa: u64, len: usize) -> Option<Vec<u8>> {
        Some(self.0[gpa as usize..][..len].to_vec())
    }
}

/// The firmware starts this device before Linux does, never writes a queue
/// size, and waits for the answer for ever.
#[test]
fn a_queue_whose_size_was_left_alone_is_served() {
    let folder = Linux::new("firmware");
    let mut fs = VirtioPciFs::new(folder.dir.join("shared"));
    let mut ram = Ram(vec![0; 0x5000]);
    let (desc, avail, used, request, reply) = (0x1000, 0x2000u64, 0x3000, 0x4000, 0x4800);
    // GETATTR of the shared folder: its header, then the reply's buffer.
    ram.0[request + 4] = 3;
    ram.0[request + 16] = 1;
    for (at, address, len, flags) in [(0, request, 56u32, 1u16), (16, reply, 256, 2)] {
        ram.write_bytes(desc + at, &(address as u64).to_le_bytes());
        ram.write_bytes(desc + at + 8, &len.to_le_bytes());
        ram.write_bytes(desc + at + 12, &flags.to_le_bytes());
        ram.write_bytes(desc + at + 14, &1u16.to_le_bytes());
    }
    ram.write_bytes(avail + 2, &1u16.to_le_bytes());
    for (offset, size, value) in [
        (COMMON_QUEUE_SELECT, 2, 1),
        (COMMON_QUEUE_DESC, 8, desc),
        (COMMON_QUEUE_DRIVER, 8, avail),
        (COMMON_QUEUE_DEVICE, 8, used),
        (COMMON_QUEUE_ENABLE, 2, 1),
        (COMMON_DEVICE_STATUS, 1, 15),
        (PCI_NOTIFY_CFG_OFFSET, 2, 1),
    ] {
        fs.access(offset, MmioOp::Write { size, value }, &mut ram);
    }
    fs.finish_requests(&mut ram).unwrap();
    assert_eq!(ram.0[used as usize + 2], 1);
    assert_eq!(ram.0[reply], 16 + 104);
}

/// Linux keeps node and handle numbers over a suspend.
#[test]
fn what_linux_had_open_is_open_again_after_a_suspend() {
    let mut linux = Linux::new("suspend");
    let shared = linux.dir.join("shared");
    std::fs::write(shared.join("gone"), "gone").unwrap();
    let sub = linux.look(1, "sub").unwrap();
    let gone = linux.look(1, "gone").unwrap();
    let file = linux.look(sub, "hello").unwrap();
    let open = |linux: &mut Linux, opcode, node| first(&linux.ask(opcode, node, &[0; 8]).unwrap());
    let (hello, lost) = (open(&mut linux, 14, file), open(&mut linux, 14, gone));
    let list = open(&mut linux, 27, sub);
    std::fs::write(shared.join("saved"), "before").unwrap();
    let old = linux.look(1, "saved").unwrap();
    let half_read = open(&mut linux, 14, old);

    let saved = linux.server.save();
    std::fs::remove_file(shared.join("gone")).unwrap();
    symlink("../secret", shared.join("gone")).unwrap();
    replace(&shared.join("saved"), "after");
    linux.server = FolderServer::new(shared);
    linux.server.restore(&saved);

    assert_eq!(linux.ask(15, file, &at(hello, 6)).unwrap(), b"from the Mac");
    assert_eq!(linux.ask(15, gone, &at(lost, 0)), Err(116));
    assert_eq!(linux.ask(15, old, &at(half_read, 0)), Err(116));
    // Not a listing with something missing, which a sync would delete.
    assert_eq!(linux.ask(28, sub, &at(list, 0)), Err(116));
    assert_eq!(linux.look(sub, "hello").unwrap(), file);
    let new = open(&mut linux, 14, file);
    assert!(new > list, "a number Linux knows is not given twice");
}

#[test]
fn reconnecting_the_folder_does_not_repair_an_open_file() {
    let mut linux = Linux::new("reconnect");
    let shared = linux.dir.join("shared");
    let away = linux.dir.join("away");
    let sub = linux.look(1, "sub").unwrap();
    let file = linux.look(sub, "hello").unwrap();
    let handle = first(&linux.ask(14, file, &[0; 8]).unwrap());
    let saved = linux.server.save();
    std::fs::rename(&shared, &away).unwrap();
    linux.server = FolderServer::new(shared.clone());
    linux.server.restore(&saved);
    assert!(linux.server.has_stale_files());
    std::fs::rename(away, shared).unwrap();
    let sub = linux.look(1, "sub").unwrap();
    let fresh = linux.look(sub, "hello").unwrap();
    assert_eq!(linux.ask(15, file, &at(handle, 0)), Err(116));
    assert_eq!(linux.read(fresh).unwrap(), b"hello from the Mac");
    assert_eq!(linux.ask(15, file, &at(handle, 0)), Err(116));
    assert!(linux.server.has_stale_files());
    linux.ask(18, file, &at(handle, 0)).unwrap();
    assert!(!linux.server.has_stale_files());
}

#[test]
fn a_missing_folder_is_an_error_until_it_is_there() {
    let mut linux = Linux::new("missing");
    let later = linux.dir.join("later");
    linux.server = FolderServer::new(later.clone());
    assert_eq!(linux.ask(3, 1, &[0; 16]).unwrap().len(), 104);
    assert_eq!(linux.look(1, "file"), Err(libc::EIO));
    assert_eq!(linux.ask(27, 1, &[0; 8]), Err(libc::EIO));
    std::fs::create_dir(&later).unwrap();
    std::fs::write(later.join("file"), "here").unwrap();
    let file = linux.look(1, "file").unwrap();
    assert_eq!(linux.read(file).unwrap(), b"here");
}

/// As an app on the Mac saves: a new file takes the old one's name.
fn replace(file: &std::path::Path, text: &str) {
    let new = file.with_extension("new");
    std::fs::write(&new, text).unwrap();
    std::fs::rename(new, file).unwrap();
}

#[test]
fn a_file_replaced_on_the_mac_is_another_file_in_linux() {
    let mut linux = Linux::new("replaced");
    let file = linux.dir.join("shared/file");
    std::fs::write(&file, "the old one").unwrap();
    let old = linux.look(1, "file").unwrap();
    let handle = first(&linux.ask(14, old, &[0; 8]).unwrap());
    replace(&file, "new");

    let new = linux.look(1, "file").unwrap();
    assert_ne!(new, old);
    assert_eq!(linux.read(new).unwrap(), b"new");
    // A copy under way goes on to the old one's end.
    let size = |reply: Vec<u8>| u64::from_le_bytes(reply[24..32].try_into().unwrap());
    assert_eq!(size(linux.ask(3, old, &[0; 16]).unwrap()), 11);
    assert_eq!(linux.ask(15, old, &at(handle, 4)).unwrap(), b"old one");
    assert_eq!(linux.ask(14, old, &[0; 8]), Err(116));

    linux.ask(18, old, &at(handle, 0)).unwrap();
    assert_eq!(linux.ask(3, old, &[0; 16]), Err(116));
    let mut forget = vec![0; 40];
    forget[4] = 2;
    forget[16..24].copy_from_slice(&old.to_le_bytes());
    forget.extend_from_slice(&1u64.to_le_bytes());
    assert!(linux.server.answer(&forget, 0).is_none());
    assert_eq!(linux.look(1, "file").unwrap(), new);
}

/// As when a drive is unplugged and comes back.
#[test]
fn a_folder_made_again_at_its_path_is_the_one_shared() {
    let mut linux = Linux::new("again");
    let shared = linux.dir.join("shared");
    linux.look(1, "sub").unwrap();
    std::fs::rename(&shared, linux.dir.join("away")).unwrap();
    linux.ask(3, 1, &[0; 16]).unwrap();
    assert_eq!(linux.look(1, "sub"), Err(libc::EIO));
    std::fs::create_dir(&shared).unwrap();
    std::fs::write(shared.join("new"), "back").unwrap();
    linux.ask(3, 1, &[0; 16]).unwrap();
    let new = linux.look(1, "new").unwrap();
    assert_eq!(linux.read(new).unwrap(), b"back");
}

#[test]
fn a_new_mount_looks_up_the_current_folder_even_before_getattr() {
    let mut linux = Linux::new("remount");
    let shared = linux.dir.join("shared");
    std::fs::write(shared.join("doc"), "before").unwrap();
    let before = linux.look(1, "doc").unwrap();
    assert_eq!(linux.read(before).unwrap(), b"before");
    linux.ask(38, 1, &[]).unwrap(); // DESTROY
    std::fs::rename(&shared, linux.dir.join("away")).unwrap();
    std::fs::create_dir(&shared).unwrap();
    std::fs::write(shared.join("doc"), "after").unwrap();
    let mut init = [0; 64];
    init[0] = 7;
    init[4] = 31;
    linux.ask(26, 0, &init).unwrap(); // INIT
    let current = linux.look(1, "doc").unwrap();
    assert_eq!(linux.read(current).unwrap(), b"after");
}

/// The firmware waits for INIT, so a drive that does not answer must not hold
/// it up. Opening a FIFO waits like such a drive.
#[test]
fn linux_starts_while_the_folder_does_not_answer() {
    let folder = Linux::new("stalled");
    let fifo = std::ffi::CString::new(folder.dir.join("fifo").to_str().unwrap()).unwrap();
    // SAFETY: a NUL-terminated path.
    assert_eq!(unsafe { libc::mkfifo(fifo.as_ptr(), 0o600) }, 0);
    let path = folder.dir.join("fifo");
    let (done, answered) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let mut request = vec![0; 40 + 64];
        request[4] = 26;
        request[40] = 7;
        done.send(FolderServer::new(path).answer(&request, 8192))
    });
    let reply = answered.recv_timeout(Duration::from_secs(5)).unwrap();
    assert_eq!(reply.unwrap()[4..8], [0; 4]);
}
