//! Files dragged out of Windows. When the pointer leaves the Mac display with the button held, the
//! app appends `BVDRAGOUT <id> <b64(folder)>` to the control file. The agent takes the drag under
//! way in Windows (DRAGOUT) and lists its files as CLIPXF does; they come over with GETRANGE into
//! the folder, checked and marked as a clipboard copy's are (clip_files.rs). `<folder>/items` names
//! the dragged items, one `d <path>` or `f <path>` a line, so the app can start the Mac drag while
//! the bytes are still coming. The answers are log lines without a name:
//! `BVAGENT DRAGOUT none|offered|done|failed <id>`. `BVDRAGOUT cancel <id>` drops what came.
//! `BVDRAGOUT <id> <b64(folder)> <b64(path)>` brings that one file the same way ("Open on Mac").

use super::*;

#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) enum FileOutReq {
    /// `DRAGOUT` -> `OK DRAGOUT <count> <b64(list)|->`: takes the drag under way in Windows.
    /// With a path (base64), that file instead.
    Take { id: String, folder: PathBuf, path: Option<String> },
    /// The next GETRANGE of this drag's files.
    Range { id: String },
}

struct ActiveOut {
    id: String,
    files: RangePull,
    entries: usize,
    bytes: u64,
}

#[derive(Default)]
pub(super) struct FileOut {
    /// Drags whose files are coming, one after another.
    active: VecDeque<ActiveOut>,
}

pub(super) fn is_file_out_range(req: &ServiceReq) -> bool {
    matches!(req, ServiceReq::FileOut(FileOutReq::Range { .. }))
}

fn say(what: &str, id: &str, rest: &str) {
    println!("BVAGENT DRAGOUT {what} {id}{rest}");
}

impl AgentConsoleHarness {
    /// `<id> <b64(folder)> [<b64(path)>]` or `cancel <id>` from a `BVDRAGOUT` control line.
    pub(super) fn submit_file_out(&mut self, request: &str) {
        let Some((first, second)) = request.split_once(' ') else {
            return;
        };
        if first == "cancel" {
            return self.end_file_out(second, None);
        }
        let (second, path) = match second.split_once(' ') {
            Some((folder, path)) => (folder, Some(path.to_owned())),
            None => (second, None),
        };
        let path_ok = path.as_deref().is_none_or(|path| base64_decode(path).is_ok_and(|path| !path.is_empty()));
        let folder = base64_decode(second).ok().and_then(|path| String::from_utf8(path).ok());
        let id_ok = first.len() <= 64 && first.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-');
        match folder {
            Some(folder) if id_ok && path_ok && folder.starts_with('/') => {
                // Next on the wire: the user holds the button meanwhile.
                let (id, folder) = (first.to_owned(), folder.into());
                self.queue.push_front(ServiceReq::FileOut(FileOutReq::Take { id, folder, path }));
            }
            _ if id_ok => say("none", first, ""),
            _ => {}
        }
    }

    /// The files of the first drag take turns with other traffic, a range at a time.
    pub(super) fn enqueue_file_out(&mut self) {
        if let Some(active) = self.file_out.active.front() {
            if !self.any_pending(is_file_out_range) {
                let id = active.id.clone();
                self.queue.push_back(ServiceReq::FileOut(FileOutReq::Range { id }));
            }
        }
    }

    pub(super) fn file_out_running(&self) -> bool {
        !self.file_out.active.is_empty() || self.any_pending(|req| matches!(req, ServiceReq::FileOut(_)))
    }

    /// False drops the request: its drag has ended.
    pub(super) fn write_file_out_line(&mut self, req: &FileOutReq) -> bool {
        match req {
            FileOutReq::Take { path, .. } => {
                let path = path.as_deref().map_or(String::new(), |path| format!(" {path}"));
                let _ = writeln!(self.service_line_scratch, "DRAGOUT{path}");
            }
            FileOutReq::Range { id } => {
                let active = self.file_out.active.iter().find(|active| active.id == *id);
                return active.is_some_and(|active| active.files.write_line(&mut self.service_line_scratch));
            }
        }
        true
    }

    /// A reply line to the FileOut request in flight; false leaves it to the others.
    pub(super) fn handle_file_out_line(&mut self, line: &str, now: Instant) -> bool {
        let Some((ServiceReq::FileOut(req), _)) = self.in_flight.as_ref() else {
            return false;
        };
        match req.clone() {
            FileOutReq::Take { id, folder, .. } => {
                let listed = line.strip_prefix("OK DRAGOUT ");
                let refused = line.starts_with("ERR DRAGOUT") || parse_out_line(line).is_some();
                if listed.is_none() && !refused {
                    return false;
                }
                self.complete_in_flight();
                self.offer_file_out(id, &folder, listed.unwrap_or("0 -"));
            }
            FileOutReq::Range { id } => {
                let Some(part) = RangePart::parse(line) else {
                    return false;
                };
                if part.is_last() {
                    self.complete_in_flight();
                }
                // A cancelled drag's range is read to its end all the same.
                let Some(active) = self.file_out.active.iter_mut().find(|active| active.id == id) else {
                    return true;
                };
                let done = match part {
                    RangePart::Begin(rest) => active.files.range_begin(rest),
                    RangePart::Chunk(rest) => active.files.range_chunk(rest),
                    RangePart::End => active.files.range_end().map(drop),
                    RangePart::Error => Err("get-error"),
                };
                match done {
                    Err(reason) => self.end_file_out(&id, Some(reason)),
                    Ok(()) if active.files.pending.is_empty() => self.finish_file_out(&id, now),
                    Ok(()) => {}
                }
            }
        }
        true
    }

    fn offer_file_out(&mut self, id: String, folder: &Path, part: &str) {
        let with_text = format!("{part} -");
        let list = match parse_files_part(&with_text) {
            Some((GuestFiles::Listed(list), ..)) => list,
            Some((GuestFiles::Unlisted(count), ..)) => return say("failed", &id, &format!(" too-large files={count}")),
            _ => return say("none", &id, ""),
        };
        let bytes = list.iter().filter(|file| !file.dir).fold(0u64, |sum, file| sum.saturating_add(file.bytes));
        match self.stage_file_out(&list, folder, bytes) {
            Ok(files) => {
                let items = list.iter().filter(|file| file.top).count();
                say("offered", &id, &format!(" items={items} files={} bytes={bytes}", list.len()));
                let empty = files.pending.is_empty();
                self.file_out.active.push_back(ActiveOut { id: id.clone(), files, entries: list.len(), bytes });
                if empty {
                    self.finish_file_out(&id, Instant::now());
                }
            }
            Err(reason) => say("failed", &id, &format!(" {reason}")),
        }
    }

    fn stage_file_out(&self, list: &[GuestFile], folder: &Path, bytes: u64) -> Result<RangePull, &'static str> {
        if list.len() > CLIP_FILES_BIG_MAX_ENTRIES || bytes > CLIP_FILES_BIG_MAX_BYTES {
            return Err("too-large");
        }
        let plan = plan_guest_files(list).ok_or("unsafe-path")?;
        let name = folder.file_name().and_then(|name| name.to_str()).ok_or("staging-error")?;
        let staging = create_staging(folder.parent().ok_or("staging-error")?, name).map_err(|_| "staging-error")?;
        let files = RangePull::new(staging, plan.files);
        let ready = || {
            let free = std::fs::File::open(&files.staging).and_then(|dir| free_bytes(&dir)).unwrap_or(u64::MAX);
            if free < bytes.saturating_add(self.clip_files_stage.free_margin) {
                return Err("low-space");
            }
            plan.dirs.iter().try_for_each(|dir| create_staged_dir(&files.staging, dir))?;
            let tops = list.iter().filter(|file| file.top).zip(&plan.tops);
            let items: String = tops
                .map(|(file, rel)| format!("{} {}\n", if file.dir { 'd' } else { 'f' }, rel.display()))
                .collect();
            std::fs::write(files.staging.join("items"), items).map_err(|_| "staging-error")
        };
        match ready() {
            Ok(()) => Ok(files),
            Err(reason) => {
                files.discard();
                Err(reason)
            }
        }
    }

    fn finish_file_out(&mut self, id: &str, now: Instant) {
        let Some(at) = self.file_out.active.iter().position(|active| active.id == id) else {
            return;
        };
        let done = self.file_out.active.remove(at).expect("position was found");
        say("done", id, &format!(" files={} bytes={} t={}", done.entries, done.bytes, self.t_ms(now)));
    }

    /// End a drag's copy and delete what came of it; with a reason it failed, else the app asked.
    pub(super) fn end_file_out(&mut self, id: &str, reason: Option<&str>) {
        let Some(at) = self.file_out.active.iter().position(|active| active.id == id) else {
            return;
        };
        self.file_out.active.remove(at).expect("position was found").files.discard();
        if let Some(reason) = reason {
            say("failed", id, &format!(" {reason}"));
        }
    }

    /// The agent stopped answering `req`, or went away (`None`): no copy can go on.
    pub(super) fn abort_file_out(&mut self, req: Option<FileOutReq>, reason: &str) {
        if req.is_none() {
            // A restart drops queued requests too. The app waits for each Take's id before
            // admitting another copy. Ranges get their single failure via the active copy below.
            self.queue.retain(|pending| match pending {
                ServiceReq::FileOut(FileOutReq::Take { id, .. }) => {
                    say("failed", id, &format!(" {reason}"));
                    false
                }
                ServiceReq::FileOut(FileOutReq::Range { .. }) => false,
                _ => true,
            });
        } else if let Some(FileOutReq::Take { id, .. }) = req {
            say("failed", &id, &format!(" {reason}"));
        }
        while let Some(id) = self.file_out.active.front().map(|active| active.id.clone()) {
            self.end_file_out(&id, Some(reason));
        }
    }
}

#[cfg(test)]
#[path = "file_out_tests.rs"]
mod tests;
