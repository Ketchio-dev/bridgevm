//! The TPM's state files, in the format swtpm 0.10 writes.
//!
//! The format was taken from swtpm's source (BSD-3-Clause, Copyright IBM
//! Corporation; see THIRD-PARTY-NOTICES.md). This implementation is BridgeVM's.
//!
//! VMs made while BridgeVM ran the swtpm program keep their TPM: names, header,
//! encryption and lock file are the same. All integers are big-endian.
//!
//! - Header, 10 bytes: version 2, minimum version 1, header size (u16), flags
//!   (u16), size of the whole file (u32).
//! - Then records of a tag (u16), a length (u32) and that many bytes: either
//!   the plain state, or the AES-256-CBC ciphertext, its HMAC-SHA256 and the IV.
//! - The plaintext is padded to 32 bytes, each padding byte holding the padding's
//!   length. The IV record has 32 bytes, of which AES uses the first 16. The
//!   HMAC, under the same key, covers the ciphertext and then the IV record.

use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::sync::mpsc::{channel, Sender};
use std::time::Duration;

const HEADER: usize = 10;
const VERSION: u8 = 2;
const FLAG_ENCRYPTED: u16 = 0x01;
const FLAG_256_BIT_KEY: u16 = 0x08;
const TAG_PLAIN: u16 = 1;
const TAG_ENCRYPTED: u16 = 2;
const TAG_HMAC: u16 = 3;
const TAG_IV: u16 = 6;
const BLOCK: usize = 32;

/// The AES-256 key of one VM's TPM state, cleared when dropped.
pub struct StateKey([u8; 32]);

impl StateKey {
    pub fn read(mut from: impl io::Read) -> io::Result<Self> {
        let mut key = Self([0; 32]);
        from.read_exact(&mut key.0)?;
        Ok(key)
    }
}

impl Drop for StateKey {
    fn drop(&mut self) {
        // SAFETY: plain bytes this value owns; volatile, so the clear is not left out.
        unsafe { std::ptr::write_volatile(&mut self.0, [0; 32]) };
    }
}

/// One VM's state directory, locked for this process.
pub(super) struct StateDir {
    path: PathBuf,
    key: Option<StateKey>,
    /// Asks for a flush of what `store` wrote.
    flusher: Sender<()>,
    /// The lock ends when any descriptor of the file closes, so this is the only one.
    _lock: File,
}

impl StateDir {
    pub(super) fn open(path: PathBuf, key: Option<StateKey>) -> io::Result<Self> {
        fs::create_dir_all(&path)?;
        let lock = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(path.join(".lock"))?;
        // SAFETY: flock is plain data; zero is the whole file.
        let mut whole: libc::flock = unsafe { std::mem::zeroed() };
        whole.l_type = libc::F_WRLCK as libc::c_short;
        whole.l_whence = libc::SEEK_SET as libc::c_short;
        // SAFETY: a live descriptor, and `whole` outlives the call.
        if unsafe { libc::fcntl(lock.as_raw_fd(), libc::F_SETLK, &whole) } == -1 {
            return Err(io::Error::other(
                "another process is using this VM's TPM state",
            ));
        }
        let stored = path.clone();
        let flusher = flusher(move || {
            if let Err(error) = sync(&stored, super::libtpms::PERMANENT) {
                crate::host_log::err(format_args!(
                    "TPM: its state may not survive a power loss: {error}"
                ));
            }
        })?;
        Ok(Self {
            path,
            key,
            flusher,
            _lock: lock,
        })
    }

    fn file(&self, name: &str) -> PathBuf {
        file(&self.path, name)
    }

    /// The state, or None when there is no such file. A file that is there but
    /// does not open under this key is an error, never "no state".
    pub(super) fn load(&self, name: &str) -> io::Result<Option<Vec<u8>>> {
        match fs::read(self.file(name)) {
            Ok(bytes) => open(&bytes, self.key.as_ref()).map(Some),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(error) => Err(error),
        }
    }

    /// Replaces the file whole; a crash or power loss leaves the old or the new one.
    /// The guest waits for this, so it only orders the writes; the flush follows.
    pub(super) fn store(&self, name: &str, state: &[u8]) -> io::Result<()> {
        let staged = self.path.join(format!("TMP2-00.{name}"));
        let mut file = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(&staged)?;
        file.write_all(&seal(state, self.key.as_ref())?)?;
        // SAFETY: a live descriptor; the command takes no argument.
        if unsafe { libc::fcntl(file.as_raw_fd(), libc::F_BARRIERFSYNC) } == -1 {
            return Err(io::Error::last_os_error());
        }
        fs::rename(staged, self.file(name))?;
        let _ = self.flusher.send(());
        Ok(())
    }

    /// The stored file survives a power loss once this returns (F_FULLFSYNC).
    pub(super) fn sync(&self, name: &str) -> io::Result<()> {
        sync(&self.path, name)
    }

    pub(super) fn remove(&self, name: &str) -> io::Result<()> {
        match fs::remove_file(self.file(name)) {
            Err(error) if error.kind() != io::ErrorKind::NotFound => Err(error),
            _ => Ok(()),
        }
    }
}

fn file(directory: &Path, name: &str) -> PathBuf {
    directory.join(format!("tpm2-00.{name}"))
}

fn sync(directory: &Path, name: &str) -> io::Result<()> {
    File::open(file(directory, name))?.sync_all()?;
    // Its new name. A network drive may refuse this for a directory.
    let _ = File::open(directory)?.sync_all();
    Ok(())
}

/// A thread that calls `flush` once for all requests of half a second. The guest's disk
/// is flushed within a second (nvme/flush_mode.rs); if the TPM came later, a power loss
/// could leave a BitLocker key on the disk that is newer than the TPM's.
fn flusher(flush: impl Fn() + Send + 'static) -> io::Result<Sender<()>> {
    let (request, requests) = channel();
    std::thread::Builder::new()
        .name("tpm-flush".into())
        .spawn(move || {
            while requests.recv().is_ok() {
                std::thread::sleep(Duration::from_millis(500));
                while requests.try_recv().is_ok() {}
                flush();
            }
        })?;
    Ok(request)
}

fn invalid(what: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, format!("TPM state: {what}"))
}

fn seal(state: &[u8], key: Option<&StateKey>) -> io::Result<Vec<u8>> {
    let mut records = Vec::new();
    let mut record = |tag: u16, bytes: &[u8]| {
        records.extend_from_slice(&tag.to_be_bytes());
        records.extend_from_slice(&(bytes.len() as u32).to_be_bytes());
        records.extend_from_slice(bytes);
    };
    let flags = if let Some(key) = key {
        let mut iv = [0u8; BLOCK];
        // SAFETY: getentropy fills exactly this buffer.
        if unsafe { libc::getentropy(iv.as_mut_ptr().cast(), iv.len()) } != 0 {
            return Err(io::Error::last_os_error());
        }
        let padding = BLOCK - state.len() % BLOCK;
        let mut padded = state.to_vec();
        padded.resize(state.len() + padding, padding as u8);
        let encrypted = aes_cbc(CC_ENCRYPT, key, &iv, &padded)?;
        record(TAG_ENCRYPTED, &encrypted);
        record(TAG_HMAC, &hmac(key, &encrypted, &iv));
        record(TAG_IV, &iv);
        FLAG_ENCRYPTED | FLAG_256_BIT_KEY
    } else {
        record(TAG_PLAIN, state);
        0
    };
    let mut file = vec![VERSION, 1];
    file.extend_from_slice(&(HEADER as u16).to_be_bytes());
    file.extend_from_slice(&flags.to_be_bytes());
    file.extend_from_slice(&((HEADER + records.len()) as u32).to_be_bytes());
    file.extend_from_slice(&records);
    Ok(file)
}

fn open(file: &[u8], key: Option<&StateKey>) -> io::Result<Vec<u8>> {
    let header = file.get(..HEADER).ok_or_else(|| invalid("too short"))?;
    let size = u32::from_be_bytes([header[6], header[7], header[8], header[9]]);
    if header[0] != VERSION || header[1] > VERSION || header[2..4] != [0, HEADER as u8] {
        return Err(invalid("unknown format"));
    }
    if size as usize != file.len() {
        return Err(invalid("incomplete file"));
    }
    let record = |wanted: u16| {
        let mut rest = &file[HEADER..];
        while let Some((head, tail)) = rest.split_at_checked(6) {
            let length = u32::from_be_bytes([head[2], head[3], head[4], head[5]]) as usize;
            let (bytes, next) = tail.split_at_checked(length)?;
            if head[..2] == wanted.to_be_bytes() {
                return Some(bytes);
            }
            rest = next;
        }
        None
    };
    let Some(key) = key else {
        return record(TAG_PLAIN)
            .map(<[u8]>::to_vec)
            .ok_or_else(|| invalid("encrypted, but no key was given"));
    };
    let (Some(encrypted), Some(mac), Some(iv)) =
        (record(TAG_ENCRYPTED), record(TAG_HMAC), record(TAG_IV))
    else {
        return Err(invalid("not encrypted, or damaged"));
    };
    let expected = hmac(key, encrypted, iv);
    let differs = mac.iter().zip(&expected).fold(0, |all, (a, b)| all | a ^ b);
    if mac.len() != expected.len() || differs != 0 {
        return Err(invalid("the key does not match, or the file is damaged"));
    }
    if iv.len() != BLOCK || encrypted.is_empty() || encrypted.len() % BLOCK != 0 {
        return Err(invalid("bad encryption record"));
    }
    let mut state = aes_cbc(CC_DECRYPT, key, iv, encrypted)?;
    let padding = usize::from(*state.last().expect("not empty"));
    if !(1..=BLOCK).contains(&padding) {
        return Err(invalid("bad padding"));
    }
    state.truncate(state.len() - padding);
    Ok(state)
}

// macOS CommonCrypto, part of libSystem.
const CC_ENCRYPT: u32 = 0;
const CC_DECRYPT: u32 = 1;
const CC_AES: u32 = 0;
const CC_HMAC_SHA256: u32 = 2;

extern "C" {
    fn CCCrypt(
        operation: u32,
        algorithm: u32,
        options: u32,
        key: *const u8,
        key_length: usize,
        iv: *const u8,
        input: *const u8,
        input_length: usize,
        output: *mut u8,
        output_available: usize,
        output_moved: *mut usize,
    ) -> i32;
    fn CCHmac(
        algorithm: u32,
        key: *const u8,
        key_length: usize,
        data: *const u8,
        data_length: usize,
        mac: *mut u8,
    );
}

fn aes_cbc(operation: u32, key: &StateKey, iv: &[u8], input: &[u8]) -> io::Result<Vec<u8>> {
    let mut output = vec![0u8; input.len()];
    let mut moved = 0;
    // SAFETY: every pointer comes with its buffer's length, and `iv` has at
    // least AES's 16 bytes. Options 0 is CBC without padding.
    let status = unsafe {
        CCCrypt(
            operation,
            CC_AES,
            0,
            key.0.as_ptr(),
            key.0.len(),
            iv.as_ptr(),
            input.as_ptr(),
            input.len(),
            output.as_mut_ptr(),
            output.len(),
            &mut moved,
        )
    };
    if status != 0 || moved != input.len() {
        return Err(io::Error::other(format!("AES failed ({status})")));
    }
    Ok(output)
}

fn hmac(key: &StateKey, encrypted: &[u8], iv: &[u8]) -> [u8; 32] {
    let covered = [encrypted, iv].concat();
    let mut mac = [0; 32];
    // SAFETY: both inputs come with their lengths; SHA-256 writes 32 bytes.
    unsafe {
        CCHmac(
            CC_HMAC_SHA256,
            key.0.as_ptr(),
            key.0.len(),
            covered.as_ptr(),
            covered.len(),
            mac.as_mut_ptr(),
        )
    };
    mac
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU32, Ordering};
    use std::sync::Arc;

    #[test]
    fn a_burst_of_writes_is_flushed_once_within_a_second() {
        let flushes = Arc::new(AtomicU32::new(0));
        let counted = Arc::clone(&flushes);
        let request = flusher(move || {
            counted.fetch_add(1, Ordering::Relaxed);
        })
        .unwrap();
        for expected in [1, 2] {
            for _ in 0..5 {
                request.send(()).unwrap();
            }
            std::thread::sleep(Duration::from_secs(1));
            assert_eq!(flushes.load(Ordering::Relaxed), expected);
        }
    }
}
