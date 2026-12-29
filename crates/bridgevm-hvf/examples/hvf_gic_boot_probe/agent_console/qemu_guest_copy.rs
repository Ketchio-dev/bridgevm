//! One file between the Mac and Linux, in guest-file-* calls. The Linux side is
//! only ever a new file: qemu-guest-agent can't create one exclusively and its
//! `w` modes empty an existing one, so a put opens to append, and only goes on
//! at position 0. Contents never reach run.log.

use super::*;
use serde_json::{json, Value};
use std::fs::{File, OpenOptions};
use std::io::{Read as _, Write as _};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};

const CHUNK_BYTES: usize = 256 * 1024;
/// A guest file such as /dev/zero has no end.
const MAX_BYTES: u64 = 4 << 30;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Step {
    /// Get only: `test -f`, as the agent opens folders and devices too.
    Test,
    Tested(i64),
    /// Put only: a path that opens for reading exists already.
    Check,
    Open,
    /// Put only: nothing may be in the file.
    Seek,
    Data,
    Close,
}

pub(super) struct GuestCopy {
    /// A put reads one open Mac file, never chunks from different saves.
    source: Option<SourceVersion>,
    linux: String,
    mac_path: PathBuf,
    /// The source of a put; the new file of a get, once Linux's file opened.
    mac: Option<File>,
    /// Linux's open file. Whoever drops the copy closes it.
    pub(super) handle: Option<i64>,
    step: Step,
    pub(super) bytes: u64,
    /// What the last write had.
    sent: usize,
}

impl GuestCopy {
    pub(super) fn put(mac: PathBuf, linux: String) -> Result<Self, String> {
        let file = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(&mac)
            .map_err(|error| format!("the Mac file: {error}"))?;
        let metadata = file.metadata().map_err(|error| format!("the Mac file: {error}"))?;
        if !metadata.is_file() {
            return Err("the Mac file is not a regular file".into());
        }
        if metadata.len() > MAX_BYTES {
            return Err("the file is over 4 GiB".into());
        }
        Ok(Self::new(Some(source_version(&metadata)), linux, mac, Some(file), Step::Check))
    }

    pub(super) fn get(linux: String, mac: PathBuf) -> Self {
        Self::new(None, linux, mac, None, Step::Test)
    }

    fn new(source: Option<SourceVersion>, linux: String, mac_path: PathBuf, mac: Option<File>, step: Step) -> Self {
        Self { source, linux, mac_path, mac, handle: None, step, bytes: 0, sent: 0 }
    }

    pub(super) fn request(&mut self) -> Result<Value, String> {
        let open = |mode| json!({"execute": "guest-file-open", "arguments": {"path": self.linux, "mode": mode}});
        if self.step == Step::Data && self.source.is_none() {
            return Ok(json!({"execute": "guest-file-read",
                "arguments": {"handle": self.handle, "count": CHUNK_BYTES}}));
        }
        if self.step == Step::Data {
            let mut chunk = Vec::new();
            let mac = self.mac.as_mut().ok_or("the Mac file is closed")?;
            mac.take(CHUNK_BYTES as u64)
                .read_to_end(&mut chunk)
                .map_err(|error| format!("the Mac file: {error}"))?;
            if mac.metadata().map(|data| source_version(&data)).ok() != self.source {
                return Err("the Mac file changed during the copy; wait for it to finish saving".into());
            }
            if !chunk.is_empty() {
                self.sent = chunk.len();
                self.add(chunk.len())?;
                return Ok(json!({"execute": "guest-file-write",
                    "arguments": {"handle": self.handle, "buf-b64": base64_encode(&chunk)}}));
            }
            self.step = Step::Close;
        }
        Ok(match self.step {
            Step::Test => json!({"execute": "guest-exec",
                "arguments": {"path": "/usr/bin/test", "arg": ["-f", self.linux]}}),
            Step::Tested(pid) => json!({"execute": "guest-exec-status", "arguments": {"pid": pid}}),
            Step::Check => open("r"),
            Step::Open => open(if self.source.is_some() { "ab" } else { "rb" }),
            Step::Seek => json!({"execute": "guest-file-seek",
                "arguments": {"handle": self.handle, "offset": 0, "whence": 2}}),
            Step::Data | Step::Close => close_request(self.handle),
        })
    }

    /// True once the copy is complete.
    pub(super) fn reply(&mut self, reply: Result<Value, String>) -> Result<bool, String> {
        let value = match (self.step, reply) {
            (Step::Check, Err(_)) => {
                self.step = Step::Open;
                return Ok(false);
            }
            (_, reply) => reply?,
        };
        match self.step {
            Step::Test => self.step = Step::Tested(value["pid"].as_i64().ok_or("the agent sent no process ID")?),
            Step::Tested(_) if value["exited"] != true => {}
            Step::Tested(_) if value["exitcode"] == 0 => self.step = Step::Open,
            Step::Tested(_) => return Err("there is no regular file at this path".into()),
            Step::Check | Step::Open => {
                self.handle = Some(value.as_i64().ok_or("the agent sent no file handle")?);
                if self.step == Step::Check {
                    return Err("a file with this name already exists in Linux".into());
                }
                self.step = if self.source.is_some() { Step::Seek } else { Step::Data };
                if self.source.is_none() {
                    let new = OpenOptions::new().write(true).create_new(true).mode(0o600).open(&self.mac_path);
                    self.mac = Some(new.map_err(|error| format!("the new Mac file: {error}"))?);
                }
            }
            Step::Seek => {
                if value["position"].as_i64() != Some(0) {
                    return Err("a file with this name already exists in Linux".into());
                }
                self.step = Step::Data;
            }
            Step::Data if self.source.is_some() => {
                if value["count"].as_u64() != Some(self.sent as u64) {
                    return Err("Linux wrote only part of the file".into());
                }
            }
            Step::Data => {
                let end = value["eof"] == true;
                // GuestFileRead omits buf-b64 on some empty EOF replies, including
                // the read after an exact multiple of the requested chunk size.
                let data = match value.get("buf-b64") {
                    None if end && value["count"] == 0 => Vec::new(),
                    Some(Value::String(text)) => base64_decode(text).map_err(|_| "the agent sent invalid file data")?,
                    _ => return Err("the agent sent no file data".into()),
                };
                if data.len() > CHUNK_BYTES || value["count"].as_u64() != Some(data.len() as u64) {
                    return Err("the Linux file data did not match the reported byte count".into());
                }
                if data.is_empty() && !end {
                    return Err("Linux has nothing to read there; it may not be a regular file".into());
                }
                self.add(data.len())?;
                let mac = self.mac.as_mut().ok_or("the Mac file is closed")?;
                mac.write_all(&data).map_err(|error| format!("the new Mac file: {error}"))?;
                if end {
                    self.step = Step::Close;
                }
            }
            Step::Close => {
                self.handle = None;
                if self.source.is_none() && !self.owns_download() {
                    return Err("the destination on the Mac changed during the copy".into());
                }
                self.mac = None; // Complete: Drop must leave this file in place.
                return Ok(true);
            }
        }
        Ok(false)
    }

    fn add(&mut self, bytes: usize) -> Result<(), String> {
        self.bytes += bytes as u64;
        if self.bytes > MAX_BYTES {
            return Err("the file is over 4 GiB".into());
        }
        Ok(())
    }

    fn owns_download(&self) -> bool {
        let Some(file) = self.mac.as_ref().and_then(|file| file.metadata().ok()) else { return false };
        std::fs::symlink_metadata(&self.mac_path).is_ok_and(|path| {
            path.dev() == file.dev() && path.ino() == file.ino()
        })
    }
}

impl Drop for GuestCopy {
    fn drop(&mut self) {
        // Failed or interrupted by a service stop. Never unlink a replacement
        // at the staging path or the Mac source of an upload.
        if self.source.is_none() && self.owns_download() {
            let _ = std::fs::remove_file(&self.mac_path);
        }
    }
}

pub(super) fn close_request(handle: Option<i64>) -> Value {
    json!({"execute": "guest-file-close", "arguments": {"handle": handle}})
}
