//! Clipboard images through the resident service loop, against an in-memory
//! Mac pasteboard and a guest that answers the way `bvagent.ps1` does.

use super::*;
use crate::agent_console::agent_console_tests::tests::harness;
use crate::agent_console::host_pasteboard::{
    HostClip, PasteboardBackend, PasteboardImage, PasteboardWorker,
};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::path::PathBuf;

const DIR: &str = r"C:\Users\u\AppData\Local\Temp\BridgeVM-clip";

/// The copy-numbered clipboard lines since the last call, without `t=`, their
/// copy numbers named a, b, ... in order of first appearance across calls.
fn take_lines(names: &mut Vec<String>) -> Vec<String> {
    let lines = CLIP_LINES.with(|lines| std::mem::take(&mut *lines.borrow_mut()));
    lines
        .into_iter()
        .filter(|line| line.contains(" copy="))
        .map(|line| {
            let line = line.split(" t=").next().unwrap_or_default();
            let Some((head, copy)) = line.split_once(" copy=") else {
                return line.to_owned();
            };
            let index = names.iter().position(|seen| seen == copy).unwrap_or_else(|| {
                names.push(copy.to_owned());
                names.len() - 1
            });
            format!("{head} copy={}", char::from(b'a' + index as u8))
        })
        .collect()
}

/// A PNG header for `width` x `height` followed by `fill` bytes of `seed`,
/// so images differ in size and digest; nothing here decodes past IHDR.
fn png(width: u32, height: u32, fill: usize, seed: u8) -> Vec<u8> {
    let mut png = vec![0x89, b'P', b'N', b'G', b'\r', b'\n', 0x1a, b'\n', 0, 0, 0, 13];
    png.extend_from_slice(b"IHDR");
    png.extend_from_slice(&width.to_be_bytes());
    png.extend_from_slice(&height.to_be_bytes());
    png.extend_from_slice(&[8, 6, 0, 0, 0, 0, 0, 0, 0]);
    png.resize(png.len() + fill, seed);
    png
}

#[derive(Default)]
struct Mac {
    count: i64,
    text: Option<String>,
    image: Option<PasteboardImage>,
    image_reads: usize,
    writes: Vec<(Option<String>, Option<Vec<u8>>)>,
    html: Option<String>,
    html_reads: usize,
    /// Rich writes, (text, html).
    rich_writes: Vec<(String, String)>,
    /// Files writes, their top-level paths.
    file_writes: Vec<Vec<PathBuf>>,
    /// The file URLs on the pasteboard (a Finder copy, or our files write).
    urls: Vec<PathBuf>,
}

impl Mac {
    fn copy(&mut self, text: Option<&str>, image: Option<PasteboardImage>) {
        self.count += 1;
        self.text = text.map(str::to_owned);
        self.image = image;
        self.html = None;
        self.urls.clear();
    }
    /// A Finder copy: the items' URLs and their names as text.
    fn copy_files(&mut self, text: &str, urls: Vec<PathBuf>) {
        self.copy(Some(text), None);
        self.urls = urls;
    }
    fn copy_rich(&mut self, text: &str, html: &str) {
        self.copy(Some(text), None);
        self.html = Some(html.to_owned());
    }
}

impl PasteboardBackend for Mac {
    fn change_count(&mut self) -> i64 {
        self.count
    }
    fn get_string(&mut self) -> Option<String> {
        self.text.clone()
    }
    fn set_string(&mut self, text: &str) -> bool {
        self.copy(Some(text), None);
        self.writes.push((Some(text.to_owned()), None));
        true
    }
    fn get_image(&mut self) -> Option<PasteboardImage> {
        self.image_reads += 1;
        self.image.clone()
    }
    fn set_image(&mut self, png: &[u8], text: Option<&str>) -> bool {
        self.copy(text, Some(PasteboardImage::Png(png.to_vec())));
        self.writes.push((text.map(str::to_owned), Some(png.to_vec())));
        true
    }
    fn get_html(&mut self) -> Option<String> {
        self.html_reads += 1;
        self.html.clone()
    }
    fn set_text_html(&mut self, text: &str, html: &str) -> bool {
        self.copy_rich(text, html);
        self.rich_writes.push((text.to_owned(), html.to_owned()));
        true
    }
    fn set_files(&mut self, paths: &[PathBuf]) -> bool {
        self.copy(None, None);
        self.urls = paths.to_vec();
        self.file_writes.push(paths.to_vec());
        true
    }
    fn get_files(&mut self) -> Vec<PathBuf> {
        self.urls.clone()
    }
}

/// The guest side of the wire, as bvagent.ps1 answers it.
struct Guest {
    images: bool,
    text: String,
    image: Option<Vec<u8>>,
    files: HashMap<String, Vec<u8>>,
    put: Option<(String, Vec<u8>)>,
    /// Path the next CLIPX announces (a misbehaving agent may differ).
    announce: Option<String>,
    /// Bytes the next GET serves instead of the file.
    serve: Option<Vec<u8>>,
    /// The image part CLIPX reports instead, as the agent describes an image
    /// it does not write.
    described: Option<String>,
    /// The agent announces CF_HTML and serves CLIPXH and CLIPSETH.
    html_caps: bool,
    /// The clipboard's HTML Format bytes.
    html: Option<Vec<u8>>,
    /// The agent announces CF_HDROP (with CF_HTML) and serves CLIPXF.
    files_caps: bool,
    /// The clipboard's file list as CLIPXF names it: `<count> <b64(list)|->`.
    listing: Option<String>,
    /// The file list the clipboard changes to once a GET was served, with a
    /// CLIPCHANGED notice after the reply.
    then_listing: Option<String>,
    /// The agent announces CLIPSETFILES (with CF_HDROP) and serves it.
    set_files_caps: bool,
    /// Each CLIPSETFILES: the folder and its list.
    set_files: Vec<(String, String)>,
    /// Files GETRANGE serves by their size alone, each byte `ranged_byte(offset)`: GBs need no memory.
    big: HashMap<String, u64>,
    /// The time GETRANGE reports for every file.
    mtime: String,
    /// The large PUT being written (bvagent.ps1 large put): its temporary.
    lput: Option<LargePut>,
    /// Files a large PUT made whole: their size and SHA-256.
    lput_files: HashMap<String, (u64, [u8; 32])>,
    /// Temporaries deleted unfinished: by LPUTABORT, or by a new LPUTBEG over one.
    lput_dropped: usize,
    /// LPUTBEG answers disk-full.
    disk_full: bool,
}

/// A large PUT's temporary on the guest.
struct LargePut {
    path: String,
    total: u64,
    written: u64,
    seq: u64,
    sha: Sha256,
}

/// The byte at `offset` of a `Guest::big` file.
fn ranged_byte(offset: u64) -> u8 {
    (offset as u8).wrapping_mul(31) ^ (offset >> 11) as u8
}

impl Guest {
    fn new(images: bool) -> Self {
        Self {
            images,
            text: String::new(),
            image: None,
            files: HashMap::new(),
            put: None,
            announce: None,
            serve: None,
            described: None,
            html_caps: false,
            html: None,
            files_caps: false,
            listing: None,
            then_listing: None,
            set_files_caps: false,
            set_files: Vec::new(),
            big: HashMap::new(),
            mtime: "2026-11-11T00:00:00.0000000Z".to_owned(),
            lput: None,
            lput_files: HashMap::new(),
            lput_dropped: 0,
            disk_full: false,
        }
    }
    /// CLIPX's image part, as bvagent.ps1 describes the clipboard image.
    fn descriptor(&mut self) -> String {
        let guest_path = format!("{DIR}\\guest.png");
        match &self.image {
            _ if self.described.is_some() => self.described.clone().unwrap(),
            // As bvagent.ps1: over the side limit it is never encoded or hashed.
            Some(bytes)
                if host_pasteboard::png_size(bytes)
                    .is_some_and(|(w, h)| w.max(h) > CLIP_IMAGE_MAX_SIDE) =>
            {
                let (w, h) = host_pasteboard::png_size(bytes).unwrap();
                format!("{w} {h} 0 - -")
            }
            Some(bytes) => {
                self.files.insert(guest_path.clone(), bytes.clone());
                let (w, h) = host_pasteboard::png_size(bytes).unwrap();
                let path = self.announce.clone().unwrap_or(guest_path);
                let sha: [u8; 32] = Sha256::digest(bytes).into();
                let hex: String = sha.iter().map(|b| format!("{b:02x}")).collect();
                format!("{w} {h} {} {hex} {}", bytes.len(), base64_encode(path.as_bytes()))
            }
            None => "0 0 0 - -".to_owned(),
        }
    }
    fn b64_text(s: &str) -> String {
        String::from_utf8(base64_decode(s).unwrap()).unwrap()
    }
    fn answer(&mut self, line: &str) -> Vec<String> {
        let line = line.trim_end();
        let (verb, arg) = line.split_once(' ').unwrap_or((line, ""));
        let reply = match verb {
            "CLIPCAPS" if self.images => {
                let html = match (self.html_caps, self.files_caps, self.set_files_caps) {
                    (true, true, true) => " CF_HTML CF_HDROP CLIPSETFILES",
                    (true, true, false) => " CF_HTML CF_HDROP",
                    (true, false, _) => " CF_HTML",
                    _ => "",
                };
                format!("CLIPCAPS IMAGE_PNG {}{html}", base64_encode(DIR.as_bytes()))
            }
            "CLIPGET" => format!("CLIP {}", base64_encode(self.text.as_bytes())),
            "CLIPX" if self.images => {
                let descriptor = self.descriptor();
                format!("CLIPX {descriptor} {}", base64_encode(self.text.replace('\n', "\r\n").as_bytes()))
            }
            "CLIPXH" if self.images && self.html_caps => {
                let descriptor = self.descriptor();
                let html = match &self.html {
                    Some(html) => format!("{} {}", html.len(), base64_encode(html)),
                    None => "0 -".to_owned(),
                };
                format!("CLIPXH {descriptor} {html} {}", base64_encode(self.text.replace('\n', "\r\n").as_bytes()))
            }
            "CLIPXF" if self.images && self.html_caps && self.files_caps => {
                let descriptor = self.descriptor();
                let html = match &self.html {
                    Some(html) => format!("{} {}", html.len(), base64_encode(html)),
                    None => "0 -".to_owned(),
                };
                let files = self.listing.as_deref().unwrap_or("0 -");
                let text = base64_encode(self.text.replace('\n', "\r\n").as_bytes());
                format!("CLIPXF {descriptor} {html} {files} {text}")
            }
            "CLIPSET" => {
                self.text = Self::b64_text(arg).replace("\r\n", "\n");
                self.image = None;
                self.html = None;
                self.listing = None;
                "OK CLIPSET".to_owned()
            }
            "CLIPSETH" if self.html_caps => {
                let (text, html) = arg.split_once(' ').unwrap();
                self.text = Self::b64_text(text).replace("\r\n", "\n");
                self.image = None;
                self.html = Some(base64_decode(html).unwrap());
                self.listing = None;
                "OK CLIPSETH".to_owned()
            }
            // As bvagent.ps1: listed files must have been PUT, and the copied items become
            // the file drop that CLIPXF lists (the folders' contents after them).
            "CLIPSETFILES" if self.set_files_caps => {
                let mut fields = arg.split(' ');
                let (folder, list, text) = (fields.next().unwrap(), fields.next().unwrap(), fields.next().unwrap());
                let list = Self::b64_text(list);
                let root = format!("{DIR}\\files\\{folder}");
                let mut entries = Vec::new();
                for line in list.lines() {
                    let (dir, rel) = line.split_once('|').unwrap();
                    let path = format!("{root}\\{rel}");
                    let large = self.lput_files.get(&path).map(|(bytes, _)| *bytes as usize);
                    let bytes = match self.files.get(&path).map(Vec::len).or(large) {
                        Some(bytes) => bytes,
                        None if dir == "1" => 0,
                        None => return vec![format!("ERR CLIPSETFILES missing {rel}")],
                    };
                    let (top, mtime) = (u8::from(!rel.contains('\\')), if dir == "1" { 0 } else { 1 });
                    entries.push(format!("{dir}|{top}|{bytes}|{mtime}|{path}\n"));
                }
                let tops = entries.iter().filter(|entry| entry[2..].starts_with('1')).count();
                self.listing = Some(format!("{} {}", entries.len(), base64_encode(entries.concat().as_bytes())));
                self.text = if text == "-" { String::new() } else { Self::b64_text(text).replace("\r\n", "\n") };
                self.image = None;
                self.html = None;
                self.set_files.push((folder.to_owned(), list));
                format!("OK CLIPSETFILES {tops}")
            }
            "PUTBEG" => {
                let path = Self::b64_text(arg.split(' ').next().unwrap());
                self.put = Some((path, Vec::new()));
                "OK PUTBEG".to_owned()
            }
            "PUTCHUNK" => {
                let (seq, b64) = arg.split_once(' ').unwrap();
                self.put.as_mut().unwrap().1.extend(base64_decode(b64).unwrap());
                format!("OK PUTCHUNK {seq}")
            }
            // The header names the payload length; the payload is its own line.
            "PUTDATA" => {
                let (header, payload) = arg.split_once('\n').unwrap();
                let (seq, chars) = header.split_once(' ').unwrap();
                assert_eq!(payload.len(), chars.parse::<usize>().unwrap(), "PUTDATA {header}");
                self.put.as_mut().unwrap().1.extend(base64_decode(payload).unwrap());
                format!("OK PUTCHUNK {seq}")
            }
            "PUTEND" => {
                let (path, bytes) = self.put.take().unwrap();
                let reply = format!("PUTOK {} {}", base64_encode(path.as_bytes()), bytes.len());
                self.files.insert(path, bytes);
                reply
            }
            // As bvagent.ps1's large put: a temporary of its own, whole at LPUTEND.
            "LPUTBEG" => {
                self.lput_dropped += usize::from(self.lput.take().is_some());
                let mut fields = arg.split(' ');
                let path = Self::b64_text(fields.next().unwrap());
                let total = fields.next().unwrap().parse().unwrap();
                if self.disk_full {
                    return vec!["ERR LPUTBEG disk-full".to_owned()];
                }
                self.lput = Some(LargePut { path, total, written: 0, seq: 0, sha: Sha256::new() });
                "OK LPUTBEG".to_owned()
            }
            "LPUTDATA" => {
                let (header, payload) = arg.split_once('\n').unwrap();
                let (seq, chars) = header.split_once(' ').unwrap();
                assert_eq!(payload.len(), chars.parse::<usize>().unwrap(), "LPUTDATA {header}");
                let bytes = base64_decode(payload).unwrap();
                let Some(put) = self.lput.as_mut() else {
                    return vec!["ERR LPUTDATA no-open-put".to_owned()];
                };
                assert_eq!(seq.parse::<u64>().unwrap(), put.seq);
                put.written += bytes.len() as u64;
                assert!(put.written <= put.total, "past the total");
                put.sha.update(&bytes);
                put.seq += 1;
                format!("OK LPUTDATA {seq}")
            }
            "LPUTEND" => {
                let Some(put) = self.lput.take() else {
                    return vec!["ERR LPUTEND no-open-put".to_owned()];
                };
                assert_eq!((arg.parse::<u64>().unwrap(), put.written), (put.seq, put.total), "LPUTEND");
                let reply = format!("PUTOK {} {}", base64_encode(put.path.as_bytes()), put.written);
                self.lput_files.insert(put.path, (put.written, put.sha.finalize().into()));
                reply
            }
            "LPUTABORT" => {
                self.lput_dropped += usize::from(self.lput.take().is_some());
                "OK LPUTABORT".to_owned()
            }
            "GETRANGE" => {
                let mut fields = arg.split(' ');
                let path_b64 = fields.next().unwrap();
                let path = Self::b64_text(path_b64);
                let (offset, want): (u64, u64) = (fields.next().unwrap().parse().unwrap(), fields.next().unwrap().parse().unwrap());
                let size = match (self.files.get(&path), self.big.get(&path)) {
                    (Some(bytes), _) => bytes.len() as u64,
                    (None, Some(size)) => *size,
                    (None, None) => return vec!["ERR GETRANGE Could not find file".to_owned()],
                };
                let len = want.min(16 << 20).min(size.saturating_sub(offset));
                let bytes: Vec<u8> = match self.files.get(&path) {
                    Some(bytes) => bytes[offset as usize..(offset + len) as usize].to_vec(),
                    None => (offset..offset + len).map(ranged_byte).collect(),
                };
                let chunks: Vec<&[u8]> = bytes.chunks(768 * 1024).collect();
                let mut lines = vec![format!("GETBEG {path_b64} {len} {} {offset} {size} {}", chunks.len(), self.mtime)];
                for (seq, chunk) in chunks.iter().enumerate() {
                    lines.push(format!("GETCHUNK {seq} {}", base64_encode(chunk)));
                }
                lines.push(format!("GETEND {}", chunks.len()));
                if let Some(listing) = self.then_listing.take() {
                    self.listing = Some(listing);
                    lines.push("CLIPCHANGED".to_owned());
                }
                return lines;
            }
            "CLIPSETIMG" if self.images => {
                let (path, text) = arg.split_once(' ').unwrap();
                let bytes = self.files.remove(&Self::b64_text(path)).unwrap();
                self.text = if text == "-" { String::new() } else { Self::b64_text(text).replace("\r\n", "\n") };
                self.image = Some(bytes);
                self.html = None;
                self.listing = None;
                "OK CLIPSETIMG 1 1".to_owned()
            }
            "GET" => {
                let path = Self::b64_text(arg);
                let Some(bytes) = self.serve.take().or_else(|| self.files.get(&path).cloned()) else {
                    return vec!["ERR GET Could not find file".to_owned()];
                };
                let chunks: Vec<&[u8]> = bytes.chunks(24 * 1024).collect();
                let mut lines = vec![format!("GETBEG {arg} {} {}", bytes.len(), chunks.len())];
                for (seq, chunk) in chunks.iter().enumerate() {
                    lines.push(format!("GETCHUNK {seq} {}", base64_encode(chunk)));
                }
                lines.push(format!("GETEND {}", chunks.len()));
                if let Some(listing) = self.then_listing.take() {
                    self.listing = Some(listing);
                    lines.push("CLIPCHANGED".to_owned());
                }
                return lines;
            }
            _ => format!("OUT 255 {}", base64_encode(format!("unknown token: {verb}").as_bytes())),
        };
        vec![reply]
    }
}

struct Rig {
    h: AgentConsoleHarness,
    worker: PasteboardWorker,
    mac: Mac,
    guest: Guest,
    wire: Vec<String>,
    now: Instant,
    /// A Mac copy with nothing the guest takes (a Finder copy before file
    /// copies go to Windows), seen by the Mac poll after the next GET.
    mac_copy_after_get: bool,
    /// The same, seen while a GET is still coming in (after its GETBEG).
    mac_copy_mid_get: bool,
}

impl Rig {
    /// A resident service right after `BVAGENT SERVICE start`.
    fn new(images: bool) -> Self {
        let mut rig = Self::unsettled(images);
        rig.settle();
        rig
    }
    /// The same before its first clip interval, so both clipboards can be seeded.
    fn unsettled(images: bool) -> Self {
        let (pasteboard, worker) = HostPasteboard::test_pair();
        let mut h = harness();
        h.service = true;
        h.clipsync = true;
        h.commands.clear();
        h.pasteboard = Some(pasteboard);
        // The boot's clock resync (time_resync.rs) is not part of these flows.
        h.clock.boot_resync_queued = true;
        let now = Instant::now();
        assert!(h.next_command_line(0, now).is_none());
        Self {
            h,
            worker,
            mac: Mac::default(),
            guest: Guest::new(images),
            wire: Vec::new(),
            now,
            mac_copy_after_get: false,
            mac_copy_mid_get: false,
        }
    }
    /// One clip interval: the Mac poll, a service pass, every reply in
    /// lockstep, then the Mac applies queued writes.
    fn settle(&mut self) {
        self.now += Duration::from_secs(1);
        assert!(self.worker.poll(&mut self.mac));
        self.h.service_enqueue(self.now);
        loop {
            let mut sent = Vec::new();
            self.h
                .service_pump_with_sender(self.now, &mut |bytes| sent.push(bytes.to_vec()));
            if sent.is_empty() {
                break;
            }
            let mut wire: VecDeque<Vec<u8>> = sent.into();
            while let Some(bytes) = wire.pop_front() {
                let line = String::from_utf8(bytes).unwrap();
                // A payload line (PUTDATA, LPUTDATA) is not kept: only its header.
                self.wire.push(line.split('\n').next().unwrap_or_default().trim_end().to_owned());
                for reply in self.guest.answer(&line) {
                    let mut more = Vec::new();
                    self.h.handle_service_reply_with_sender(&reply, self.now, &mut |bytes| {
                        more.push(bytes.to_vec())
                    });
                    wire.extend(more);
                    if reply.starts_with("GETBEG ") && std::mem::take(&mut self.mac_copy_mid_get) {
                        self.mac.copy(None, None);
                        assert!(self.worker.poll(&mut self.mac));
                    }
                    if reply.starts_with("GETEND ") && std::mem::take(&mut self.mac_copy_after_get) {
                        self.mac.copy(None, None);
                        assert!(self.worker.poll(&mut self.mac));
                    }
                }
            }
        }
        assert!(self.h.in_flight.is_none());
        assert!(self.worker.apply_pending(&mut self.mac));
    }
    fn verbs(&mut self) -> Vec<String> {
        let verbs = self
            .wire
            .iter()
            .map(|line| line.split(' ').next().unwrap().to_owned())
            .filter(|verb| !["CLIPX", "CLIPXH", "CLIPXF", "CLIPGET"].contains(&verb.as_str()))
            .collect();
        self.wire.clear();
        verbs
    }
}

fn verbs(list: &[&str]) -> Vec<String> {
    list.iter().map(|verb| verb.to_string()).collect()
}

#[test]
fn clipx_and_clipcaps_parse_their_fields() {
    let digest = "ab".repeat(32);
    let path = base64_encode(br"C:\T\BridgeVM-clip\guest.png");
    let rest = format!("3 2 33 {digest} {path} {}", base64_encode(b"hi"));
    let (image, text) = parse_clipx(&rest).expect("well formed");
    let image = image.expect("image");
    assert_eq!((image.width, image.height, image.bytes), (3, 2, 33));
    assert_eq!(image.path.as_deref(), Some(r"C:\T\BridgeVM-clip\guest.png"));
    assert_eq!(text, base64_encode(b"hi"));
    assert_eq!(parse_clipx("0 0 0 - - "), Ok((None, "")));
    assert!(parse_clipx("0 0 0 -").is_err());
    assert!(parse_clipx("x 0 0 - - ").is_err());
    let dir = base64_encode(br"C:\T\BridgeVM-clip\");
    let caps = parse_clip_caps(&format!(" FUTURE_MARKER IMAGE_PNG {dir}")).expect("marker");
    assert_eq!(caps.guest_path(), r"C:\T\BridgeVM-clip\guest.png");
    assert!(parse_clip_caps("").is_none());
    assert!(parse_clip_caps(&format!(" IMAGE_PNG {}", base64_encode(b"a\nb"))).is_none());
}

#[test]
fn old_agent_keeps_text_only_and_the_mac_image_is_never_read() {
    let mut rig = Rig::new(false);
    assert!(rig.h.clip_images.is_none());
    rig.mac.copy(Some("caption"), Some(PasteboardImage::Png(png(4, 4, 10, 1))));
    rig.settle();
    rig.settle();
    assert_eq!(rig.verbs(), verbs(&["CLIPCAPS", "CLIPSET"]));
    assert_eq!(rig.guest.text, "caption");
    assert_eq!(rig.mac.image_reads, 0, "no image read without the marker");
    rig.guest.text = "guest".into();
    rig.settle();
    assert_eq!(rig.mac.writes, vec![(Some("guest".to_owned()), None)]);
}

#[test]
fn mac_image_reaches_the_guest_after_its_text() {
    let mut rig = Rig::new(true);
    assert!(rig.h.clip_images.is_some());
    let image = png(64, 32, 60 * 1024, 7);
    rig.mac.copy(Some("caption"), Some(PasteboardImage::Png(image.clone())));
    rig.settle();
    assert_eq!(
        rig.verbs(),
        verbs(&["CLIPCAPS", "CLIPSET", "PUTBEG", "PUTCHUNK", "PUTCHUNK", "PUTCHUNK", "PUTEND", "CLIPSETIMG"])
    );
    assert_eq!(rig.guest.image.as_deref(), Some(image.as_slice()));
    assert_eq!(rig.guest.text, "caption");
    // Image only: the guest's text goes with it.
    let second = png(8, 8, 100, 9);
    rig.mac.copy(None, Some(PasteboardImage::Png(second.clone())));
    rig.settle();
    assert_eq!(rig.verbs(), verbs(&["PUTBEG", "PUTCHUNK", "PUTEND", "CLIPSETIMG"]));
    assert_eq!(rig.guest.image.as_deref(), Some(second.as_slice()));
    assert_eq!(rig.guest.text, "");
}

#[test]
fn an_agent_that_takes_putdata_gets_the_image_in_mib_chunks() {
    let mut rig = Rig::new(true);
    rig.h.put_data = true;
    let image = png(1920, 1080, 2 * SHARE_PUT_DATA_CHUNK_BYTES + 5, 3);
    rig.mac.copy(Some("caption"), Some(PasteboardImage::Png(image.clone())));
    rig.settle();
    assert_eq!(
        rig.verbs(),
        verbs(&["CLIPCAPS", "CLIPSET", "PUTBEG", "PUTDATA", "PUTDATA", "PUTDATA", "PUTEND", "CLIPSETIMG"])
    );
    assert_eq!(rig.guest.image.as_deref(), Some(image.as_slice()));
}

#[test]
fn pushed_image_never_bounces_back() {
    let mut rig = Rig::new(true);
    rig.mac.copy(None, Some(PasteboardImage::Png(png(5, 5, 500, 3))));
    rig.settle();
    rig.verbs();
    for _ in 0..3 {
        rig.settle();
    }
    assert!(rig.verbs().is_empty(), "no GET, no second push");
    assert!(rig.mac.writes.is_empty(), "the guest's copy of the Mac image is not written back");
}

/// The Mac is cleared, then about 4 s of Mac polls (a clear settles after 3 s).
fn clear_on_mac(rig: &mut Rig) {
    rig.mac.copy(None, None);
    for _ in 0..40 {
        assert!(rig.worker.poll(&mut rig.mac));
    }
    rig.settle();
    rig.settle();
}

/// A password manager's auto-clear on the Mac clears Windows too while Windows
/// holds that Mac copy, and nothing comes back; a Windows copy stays.
#[test]
fn a_mac_clear_clears_only_what_the_mac_sent() {
    for images in [true, false] {
        let mut rig = Rig::new(images);
        rig.mac.copy(Some("secret"), None);
        rig.settle();
        rig.settle();
        assert_eq!(rig.guest.text, "secret");
        rig.verbs();
        clear_on_mac(&mut rig);
        assert_eq!(rig.guest.text, "", "images={images}: the password stayed in Windows");
        assert_eq!(rig.verbs(), verbs(&["CLIPSET"]));
        assert!(rig.mac.writes.is_empty(), "the clear came back to the Mac");

        rig.mac.copy(Some("mac copy"), None);
        rig.settle();
        rig.guest.text = "windows copy".into();
        rig.settle();
        assert_eq!(rig.mac.writes, vec![(Some("windows copy".to_owned()), None)]);
        rig.verbs();
        clear_on_mac(&mut rig);
        assert_eq!(rig.guest.text, "windows copy", "images={images}: a Windows copy was cleared");
        assert!(rig.verbs().is_empty());
    }
}

/// A Windows app empties the clipboard after a Mac copy reached it: the Mac
/// keeps its copy, and copying the same text on the Mac again sends it again.
#[test]
fn a_mac_recopy_reaches_windows_after_windows_emptied_its_clipboard() {
    for images in [true, false] {
        let mut rig = Rig::new(images);
        rig.mac.copy(Some("A"), None);
        rig.settle();
        rig.settle();
        assert_eq!(rig.guest.text, "A");
        rig.verbs();
        rig.guest.text.clear();
        rig.settle();
        rig.settle();
        assert_eq!(rig.mac.text.as_deref(), Some("A"), "images={images}: the empty clipboard reached the Mac");
        rig.mac.copy(Some("A"), None);
        rig.settle();
        rig.settle();
        rig.settle();
        assert_eq!(rig.guest.text, "A", "images={images}: the recopy never reached Windows");
        assert_eq!(rig.verbs(), verbs(&["CLIPSET"]), "images={images}");
        assert!(rig.mac.writes.is_empty(), "images={images}: written back to the Mac");
        assert!(rig.mac.rich_writes.is_empty(), "images={images}: written back to the Mac");
    }
}

#[test]
fn guest_image_is_checked_then_written_once_with_its_text() {
    let mut rig = Rig::new(true);
    let image = png(1920, 1080, 30 * 1024, 5);
    rig.guest.text = "cells\n".into();
    rig.guest.image = Some(image.clone());
    rig.settle();
    assert_eq!(rig.verbs(), verbs(&["CLIPCAPS", "GET"]));
    assert_eq!(
        rig.mac.writes,
        vec![
            (Some("cells\n".to_owned()), None),
            (Some("cells\n".to_owned()), Some(image)),
        ],
        "text first, then text and image in one write"
    );
    for _ in 0..3 {
        rig.settle();
    }
    assert!(rig.verbs().is_empty(), "neither fetched again nor pushed back");
    assert_eq!(rig.mac.writes.len(), 2);
}

#[test]
fn a_mac_copy_while_the_guest_image_comes_in_wins() {
    let mut rig = Rig::new(true);
    let image = png(1920, 1080, 30 * 1024, 5);
    rig.guest.text = "cells\n".into();
    rig.guest.image = Some(image.clone());
    // A Mac copy of nothing the guest takes, made while the image comes over.
    rig.mac_copy_mid_get = true;
    rig.settle();
    rig.settle();
    assert!(
        rig.mac.writes.iter().all(|(_, png)| png.is_none()),
        "the guest image replaced a newer Mac copy"
    );
}

/// A clipboard as one unit: its text and its image (a `pair_image` id).
type Pair = (Option<&'static str>, Option<u8>);
type Held = (Option<String>, Option<u8>);

fn pair_image(id: u8) -> Vec<u8> {
    png(8, 8 + u32::from(id), 200, id)
}

/// 0 for an image that is neither test image.
fn image_id(bytes: &[u8]) -> u8 {
    (1..=2).find(|id| pair_image(*id) == bytes).unwrap_or(0)
}

fn held((text, image): Pair) -> Held {
    (text.map(str::to_owned), image)
}

fn mac_held(mac: &Mac) -> Held {
    let image = match &mac.image {
        Some(PasteboardImage::Png(bytes)) => Some(image_id(bytes)),
        Some(_) => Some(0),
        None => None,
    };
    (mac.text.clone(), image)
}

fn guest_held(guest: &Guest) -> Held {
    let text = (!guest.text.is_empty()).then(|| guest.text.clone());
    (text, guest.image.as_deref().map(image_id))
}

/// Either side's (text, image) pair lands on the other side whole whenever it
/// changes, and never comes back.
#[test]
fn every_clipboard_pair_change_lands_whole_on_the_other_side() {
    const STEPS: [(&str, Pair, Pair); 7] = [
        ("none -> A", (None, None), (Some("A"), None)),
        ("A -> A+X", (Some("A"), None), (Some("A"), Some(1))),
        ("A+X -> B+X", (Some("A"), Some(1)), (Some("B"), Some(1))),
        ("B+X -> X", (Some("B"), Some(1)), (None, Some(1))),
        ("X -> Y", (None, Some(1)), (None, Some(2))),
        ("Y -> A", (None, Some(2)), (Some("A"), None)),
        ("A+X -> A", (Some("A"), Some(1)), (Some("A"), None)),
    ];
    let mut failures = Vec::new();
    for (name, from, to) in STEPS {
        // Windows copies `from`, then `to`: the Mac gets each, nothing goes back.
        let mut rig = Rig::new(true);
        rig.verbs();
        for pair in [from, to] {
            rig.guest.text = pair.0.unwrap_or("").to_owned();
            rig.guest.image = pair.1.map(pair_image);
            for _ in 0..3 {
                rig.settle();
            }
            let pushed_back = rig.verbs().iter().any(|verb| verb != "GET");
            if mac_held(&rig.mac) != held(pair) || pushed_back {
                failures.push(format!("guest->mac {name}: at {pair:?} the Mac holds {:?}", mac_held(&rig.mac)));
                break;
            }
        }
        // The Mac copies `from`, then `to`: Windows gets each, nothing comes back.
        let mut rig = Rig::new(true);
        for pair in [from, to] {
            if pair != (None, None) {
                rig.mac.copy(pair.0, pair.1.map(|id| PasteboardImage::Png(pair_image(id))));
            }
            for _ in 0..3 {
                rig.settle();
            }
            let fetched_back = rig.verbs().iter().any(|verb| verb == "GET");
            if guest_held(&rig.guest) != held(pair) || fetched_back || !rig.mac.writes.is_empty() {
                failures.push(format!("mac->guest {name}: at {pair:?} Windows holds {:?}", guest_held(&rig.guest)));
                break;
            }
        }
    }
    // Startup: a Mac image wins over the guest text polled with it ...
    let mut rig = Rig::unsettled(true);
    rig.mac.copy(None, Some(PasteboardImage::Png(pair_image(1))));
    rig.guest.text = "W".into();
    for _ in 0..3 {
        rig.settle();
    }
    if guest_held(&rig.guest) != (None, Some(1)) || !rig.mac.writes.is_empty() {
        failures.push(format!("startup mac image: Windows holds {:?}", guest_held(&rig.guest)));
    }
    // ... and a guest pair reaches an empty Mac.
    let mut rig = Rig::unsettled(true);
    rig.guest.text = "A".into();
    rig.guest.image = Some(pair_image(1));
    for _ in 0..3 {
        rig.settle();
    }
    if mac_held(&rig.mac) != (Some("A".into()), Some(1)) {
        failures.push(format!("startup guest pair: the Mac holds {:?}", mac_held(&rig.mac)));
    }
    assert!(failures.is_empty(), "{failures:#?}");
}

#[test]
fn a_new_caption_reuses_the_image_already_synced() {
    let mut rig = Rig::new(true);
    rig.verbs();
    for text in ["A", "B", ""] {
        rig.guest.text = text.into();
        rig.guest.image = Some(pair_image(1));
        rig.settle();
    }
    assert_eq!(rig.verbs(), verbs(&["GET"]), "the image is fetched once");
    assert_eq!(mac_held(&rig.mac), (None, Some(1)));
    // A Mac image that Windows re-captions comes back from the cache too.
    rig.mac.copy(Some("C"), Some(PasteboardImage::Png(pair_image(2))));
    rig.settle();
    rig.verbs();
    rig.guest.text = "D".into();
    rig.settle();
    assert!(rig.verbs().is_empty(), "no GET for the image the Mac pushed");
    assert_eq!(mac_held(&rig.mac), (Some("D".into()), Some(2)));
}

/// Each refused guest copy gets its line (the app's notice) once, also when
/// the pair it leaves for the Mac looks unchanged.
#[test]
fn every_refused_guest_copy_is_reported_once() {
    let over_bytes = format!("4000 3000 {} - -", CLIP_IMAGE_MAX_BYTES + 1);
    let over_side = format!("{} 2 0 - -", CLIP_IMAGE_MAX_SIDE + 1);
    // (case, text the guest held first, then the refused copy: its text and image part)
    let cases: [(&str, Option<&str>, &str, String); 6] = [
        ("over the byte limit, no text, empty baseline", None, "", over_bytes.clone()),
        ("over the side limit, no text, empty baseline", None, "", over_side),
        ("over the byte limit, unchanged text", Some("A"), "A", over_bytes.clone()),
        ("no digest, empty baseline", None, "", "3 3 33 - -".into()),
        ("the synced image at another path", None, "", String::new()),
        ("over the byte limit while re-learning", None, "", over_bytes.clone()),
    ];
    let mut failures = Vec::new();
    for (name, first, text, described) in cases {
        let mut rig = Rig::new(true);
        if let Some(first) = first {
            rig.guest.text = first.into();
        }
        if described.is_empty() {
            rig.guest.image = Some(pair_image(1));
        }
        rig.settle();
        rig.verbs();
        let writes = rig.mac.writes.len();
        rig.guest.text = text.into();
        if described.is_empty() {
            rig.guest.announce = Some(format!("{DIR}\\other.png"));
        } else {
            rig.guest.described = Some(described);
        }
        if name.ends_with("re-learning") {
            rig.h.last_synced.rebaseline = true;
        }
        for _ in 0..3 {
            rig.settle();
        }
        let refusals = rig.h.last_synced.image_refusals;
        let fetched = rig.verbs().iter().any(|verb| verb == "GET");
        if refusals != 1 || fetched || rig.mac.writes.len() != writes {
            failures.push(format!("{name}: {refusals} refusal lines, fetched={fetched}"));
        }
    }
    // The same refused image copied again after another copy: a line each time.
    let mut rig = Rig::new(true);
    for described in [Some(over_bytes.clone()), None, Some(over_bytes)] {
        rig.guest.text = if described.is_some() { String::new() } else { "B".into() };
        rig.guest.described = described;
        rig.settle();
        rig.settle();
    }
    if rig.h.last_synced.image_refusals != 2 {
        failures.push(format!("copied again: {} refusal lines", rig.h.last_synced.image_refusals));
    }
    assert!(failures.is_empty(), "{failures:#?}");
}

/// A Windows text over the limit is refused under its copy number, the number the same poll's
/// `unchanged` line carries, so the app's notice for it stays up (HvfClipboardImageNotice.swift).
/// Without it that line read as a later copy and cleared the notice at once.
#[test]
fn a_refused_windows_text_shares_its_copy_number_with_its_unchanged_line() {
    let mut rig = Rig::new(true);
    let mut names = Vec::new();
    rig.guest.text = "A".into();
    rig.settle();
    take_lines(&mut names);
    let bytes = 8 * 1024 * 1024 + 1;
    rig.guest.text = "x".repeat(bytes);
    rig.settle();
    assert_eq!(
        take_lines(&mut names),
        vec![
            format!("BVAGENT CLIPSYNC refused guest-text too-large bytes={bytes} limit=8388608 refusals=1 copy=b"),
            "BVAGENT CLIPSYNC guest->host unchanged copy=b".to_owned(),
        ]
    );
}

/// Every copy, either way, gets the lines the app keys its notice by: a refused
/// copy its refusal before its text, a copy that leaves the other side as it is
/// one `unchanged` line, unchanged polls and a push coming back none.
#[test]
fn every_copy_gets_its_notice_lines() {
    let big = format!("4000 3000 {} - -", CLIP_IMAGE_MAX_BYTES + 1);
    let refused = format!(
        "BVAGENT CLIPSYNC refused guest-image too-large bytes={} width=4000 height=3000 \
         limit-bytes=134217728 limit-side=16384",
        CLIP_IMAGE_MAX_BYTES + 1
    );
    let text = |copy: char| format!("BVAGENT CLIPSYNC guest->host bytes=1 copy={copy}");
    let image = format!("BVAGENT CLIPSYNC guest->host image bytes={} width=8 height=9 copy=b", pair_image(1).len());
    // (row, the guest's second copy as text and image part, the lines it adds)
    let rows: [(&str, &str, Option<String>, Vec<String>); 4] = [
        ("the same image, a new caption", "B", Some(big.clone()), vec![format!("{refused} copy=b"), text('b')]),
        ("the same image and caption polled again", "A", Some(big.clone()), vec![]),
        ("the image dropped to text only", "A", None, vec!["BVAGENT CLIPSYNC guest->host unchanged copy=b".into()]),
        ("a new image", "A", Some(String::new()), vec![image]),
    ];
    let mut failures = Vec::new();
    for (row, caption, described, expected) in rows {
        let mut rig = Rig::new(true);
        let mut names = Vec::new();
        take_lines(&mut names);
        rig.guest.text = "A".into();
        rig.guest.described = Some(big.clone());
        rig.settle();
        let first = take_lines(&mut names);
        rig.guest.text = caption.into();
        match described {
            Some(part) if part.is_empty() => {
                rig.guest.described = None;
                rig.guest.image = Some(pair_image(1));
            }
            part => rig.guest.described = part,
        }
        for _ in 0..3 {
            rig.settle();
        }
        let lines = take_lines(&mut names);
        if first != vec![format!("{refused} copy=a"), text('a')] || lines != expected {
            failures.push(format!("{row}: {first:?} then {lines:?}"));
        }
    }
    // The Mac copies T with an image over the limit: the image stays, T goes,
    // and that push coming back from the guest is no new copy.
    let mut rig = Rig::new(true);
    let mut names = Vec::new();
    take_lines(&mut names);
    let huge = PasteboardImage::TooLarge { bytes: CLIP_IMAGE_MAX_BYTES + 1, width: 9000, height: 9000 };
    rig.mac.copy(Some("T"), Some(huge));
    for _ in 0..3 {
        rig.settle();
    }
    let pushed = take_lines(&mut names);
    // The Mac then copies T alone: the guest already holds it, one line.
    rig.mac.copy(Some("T"), None);
    for _ in 0..3 {
        rig.settle();
    }
    let again = take_lines(&mut names);
    let skip = format!(
        "BVAGENT CLIPSYNC skip image too-large bytes={} width=9000 height=9000 \
         limit-bytes=134217728 limit-side=16384 copy=a",
        CLIP_IMAGE_MAX_BYTES + 1
    );
    if pushed != vec![skip, "BVAGENT CLIPSYNC host->guest bytes=1 copy=a".to_owned()]
        || again != vec!["BVAGENT CLIPSYNC host->guest unchanged copy=b".to_owned()]
    {
        failures.push(format!("mac copies: {pushed:?} then {again:?}"));
    }
    assert!(failures.is_empty(), "{failures:#?}");
}

#[test]
fn guest_image_is_refused_for_path_size_signature_and_digest() {
    // A path other than <dir>\guest.png is never fetched.
    let mut rig = Rig::new(true);
    rig.guest.announce = Some(r"C:\Windows\System32\config\SAM".into());
    rig.guest.image = Some(png(3, 3, 10, 1));
    rig.settle();
    rig.settle();
    assert_eq!(rig.verbs(), verbs(&["CLIPCAPS"]));
    // Over the side limit: never fetched.
    let mut rig = Rig::new(true);
    rig.guest.image = Some(png(CLIP_IMAGE_MAX_SIDE + 1, 2, 10, 1));
    rig.settle();
    assert_eq!(rig.verbs(), verbs(&["CLIPCAPS"]));
    // Served bytes that are no PNG, or another PNG: fetched, never written.
    for served in [b"MZ not a png at all, but long enough to fill an IHDR".to_vec(), png(3, 3, 10, 2)] {
        let mut rig = Rig::new(true);
        rig.guest.image = Some(png(3, 3, 10, 1));
        rig.guest.serve = Some(served);
        rig.settle();
        rig.settle();
        assert_eq!(rig.verbs(), verbs(&["CLIPCAPS", "GET"]), "refused once, not refetched");
        assert!(rig.mac.writes.is_empty());
    }
}

#[test]
fn oversized_mac_image_stays_on_the_mac_while_its_text_syncs() {
    let mut rig = Rig::new(true);
    let huge = PasteboardImage::TooLarge { bytes: CLIP_IMAGE_MAX_BYTES + 1, width: 9000, height: 9000 };
    rig.mac.copy(Some("caption"), Some(huge.clone()));
    rig.settle();
    assert_eq!(rig.verbs(), verbs(&["CLIPCAPS", "CLIPSET"]));
    assert_eq!(rig.guest.text, "caption");
    rig.mac.copy(None, Some(huge));
    rig.settle();
    rig.settle();
    assert!(rig.verbs().is_empty());
    assert_eq!(rig.guest.text, "caption", "the guest keeps its copy");
    assert!(rig.mac.writes.is_empty(), "nor is the Mac's image replaced");
}

#[test]
fn agent_restart_mid_push_resends_the_image_from_putbeg() {
    let mut rig = Rig::new(true);
    rig.verbs();
    let image = png(10, 10, 50 * 1024, 4);
    assert!(rig.worker.report_clip(HostClip {
        text: None,
        image: Some(HostImage::Png(host_pasteboard::admit_png(image.clone()).unwrap())),
        ..HostClip::default()
    }));
    rig.h.service_enqueue(rig.now);
    let mut sent = Vec::new();
    rig.h.service_pump_with_sender(rig.now, &mut |bytes| sent.push(bytes.to_vec()));
    assert!(String::from_utf8_lossy(&sent[0]).starts_with("PUTBEG "));
    rig.h.handle_service_reply_with_sender("OK PUTBEG", rig.now, &mut |_| {});
    rig.h.handle_service_reply_with_sender("READY GUEST v3-share2", rig.now, &mut |_| {});
    assert!(matches!(rig.h.queue.front(), Some(ServiceReq::ClipCaps)));
    rig.settle();
    assert_eq!(rig.guest.image.as_deref(), Some(image.as_slice()));
    assert!(rig.verbs().starts_with(&verbs(&["CLIPCAPS", "PUTBEG"])));
}

/// The lines about one copy share its number, a re-poll keeps it, and a later
/// copy either way gets a larger one: the app's notice is keyed by it.
#[test]
fn copy_numbers_follow_copies_not_polls() {
    let mut rig = Rig::new(true);
    rig.guest.text = "A".into();
    rig.guest.described = Some(format!("4000 3000 {} - -", CLIP_IMAGE_MAX_BYTES + 1));
    rig.settle();
    let refused = rig.h.last_synced.guest_copy;
    assert_eq!((rig.h.last_synced.image_refusals, rig.mac.text.as_deref()), (1, Some("A")));
    for _ in 0..3 {
        rig.settle();
    }
    assert_eq!(rig.h.last_synced.guest_copy, refused, "re-polls keep the number");
    rig.mac.copy(Some("M"), None);
    rig.settle();
    let mac = rig.h.last_synced.host_copy;
    assert!(mac > refused);
    rig.guest.text = "B".into();
    rig.guest.described = None;
    rig.settle();
    assert!(rig.h.last_synced.guest_copy > mac);
}

#[test]
fn notice_lines_keep_the_prefixes_the_app_matches() {
    // HvfClipboardImageNotice.swift matches these prefixes exactly.
    assert!(host_image_skip_line(40_000_000, 9000, 9000, 3, 812)
        .starts_with("BVAGENT CLIPSYNC skip image too-large bytes=40000000 width=9000 height=9000 "));
    let image = GuestImage { width: 20000, height: 300, bytes: 0, digest: None, path: None };
    let refused = guest_image_refusal_line(GuestImageRefusal::TooLarge, Some(&image), 4, 913);
    assert_eq!(
        refused,
        "BVAGENT CLIPSYNC refused guest-image too-large bytes=0 width=20000 height=300 \
         limit-bytes=134217728 limit-side=16384 copy=4 t=913"
    );
}

#[path = "clip_html_flow_tests.rs"]
mod html;

#[path = "clip_files_flow_tests.rs"]
mod files;

#[path = "clip_files_push_flow_tests.rs"]
mod files_push;

#[path = "clip_files_big_tests.rs"]
mod files_big;

/// A Windows copy of a 48 MP photo is an ~100 MB PNG: within the 128 MiB clipboard image limit both
/// sides announce, but the plain GET kept only 64 MiB, so it was fetched whole, thrown away and
/// refused as "not a PNG", with no notice and no retry.
#[test]
fn clip_image_windows_image_over_64_mib_reaches_the_mac() {
    let mut rig = Rig::new(true);
    let mut names = Vec::new();
    take_lines(&mut names);
    let image = png(8064, 6048, (64 << 20) + 1, 7);
    assert!(image.len() <= CLIP_IMAGE_MAX_BYTES);
    rig.guest.image = Some(image.clone());
    rig.settle();
    rig.settle();
    let lines = take_lines(&mut names);
    assert!(
        rig.mac.writes.iter().any(|(_, png)| png.as_deref() == Some(image.as_slice())),
        "the image did not reach the Mac: {lines:?}"
    );
}

/// The next queued request out; its line(s), empty when nothing went.
fn send_next(rig: &mut Rig) -> String {
    let mut sent = Vec::new();
    rig.h.service_pump_with_sender(rig.now, &mut |bytes| sent.push(bytes.to_vec()));
    String::from_utf8(sent.concat()).unwrap()
}

/// The guest's replies to `request`, each handled.
fn answer(rig: &mut Rig, request: &str) {
    for reply in rig.guest.answer(request) {
        rig.h.handle_service_reply_with_sender(&reply, rig.now, &mut |_| {});
    }
}

/// "Share clipboard" switched off while a Windows image comes over: with the poll that finds it on
/// the wire, its fetch queued, or its fetch on the wire. Each reply is read and dropped; the image is
/// not fetched once sharing is off and never reaches the Mac.
#[test]
fn clip_image_pull_stops_when_sharing_is_switched_off() {
    for moment in ["poll sent", "fetch queued", "fetch sent"] {
        let mut rig = Rig::new(true);
        rig.verbs();
        rig.guest.text = "cells\n".into();
        rig.guest.image = Some(png(1920, 1080, 30 * 1024, 5));
        rig.now += Duration::from_secs(1);
        rig.h.service_enqueue(rig.now);
        let poll = send_next(&mut rig);
        assert!(poll.starts_with("CLIPX"), "{poll}");
        if moment == "poll sent" {
            rig.h.switch_clipsync(false);
        }
        answer(&mut rig, &poll);
        if moment == "fetch queued" {
            rig.h.switch_clipsync(false);
        }
        let fetch = send_next(&mut rig);
        if moment == "fetch sent" {
            assert!(fetch.starts_with("GET "), "{fetch}");
            rig.h.switch_clipsync(false);
        } else {
            assert!(fetch.is_empty(), "fetched after sharing was switched off ({moment})");
        }
        if !fetch.is_empty() {
            answer(&mut rig, &fetch);
        }
        rig.settle();
        rig.settle();
        assert!(
            rig.mac.writes.iter().all(|(_, png)| png.is_none()),
            "the Windows image reached the Mac after sharing was switched off ({moment})"
        );
        if moment == "poll sent" {
            assert!(rig.mac.writes.is_empty(), "the Windows text reached the Mac after sharing was switched off");
        }
        assert!(rig.verbs().is_empty(), "{moment}");
    }
}
