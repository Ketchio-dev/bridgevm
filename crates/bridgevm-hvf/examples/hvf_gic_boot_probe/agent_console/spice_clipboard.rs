//! Text copied on the Mac or in Linux, through spice-vdagent (SPICE's "Agent
//! Protocol" document; the message and capability numbers are in the
//! spice-protocol header vd_agent.h, BSD-3-Clause).
//!
//! Messages come and go in chunks. A side that has something new to paste sends
//! GRAB with its formats; the other asks for the text with REQUEST only when it
//! wants it, and CLIPBOARD carries it. Linux's text is asked for at once, as the
//! Mac has no way to ask later. Only the clipboard is announced: the agent's
//! mouse and display features would compete with BridgeVM's own.

use super::service_thread::HostService;
use super::*;
use crate::env_flag;

/// A chunk's destination; the protocol has no others.
const CLIENT_PORT: u32 = 1;
const SERVER_PORT: u32 = 2;
const PROTOCOL: u32 = 1;
const MESSAGE_HEADER: usize = 20;
const CHUNK_MAX: usize = 2048;

const CLIPBOARD: u32 = 4;
const ANNOUNCE_CAPABILITIES: u32 = 6;
const CLIPBOARD_GRAB: u32 = 7;
const CLIPBOARD_REQUEST: u32 = 8;
const CLIPBOARD_RELEASE: u32 = 9;

const CAP_CLIPBOARD_BY_DEMAND: u32 = 1 << 5;
/// Clipboard messages start with a word naming the selection: 0 is the
/// clipboard, the others are what is marked with the mouse.
const CAP_CLIPBOARD_SELECTION: u32 = 1 << 6;
const OUR_CAPS: u32 = CAP_CLIPBOARD_BY_DEMAND | CAP_CLIPBOARD_SELECTION;

const NO_DATA: u32 = 0;
const UTF8_TEXT: u32 = 1;

/// "Share clipboard" as the app last switched it; qemu_guest_agent.rs reads the file.
static SHARED: AtomicBool = AtomicBool::new(false);

pub(super) fn switch(on: bool) {
    SHARED.store(on, Ordering::Release);
    println!("BVAGENT CLIPSYNC {}", if on { "on" } else { "off" });
}

#[derive(Debug, PartialEq)]
enum Incoming {
    Message(u32, Vec<u8>),
    OversizedText,
}

pub struct SpiceClipboard {
    pasteboard: Option<HostPasteboard>,
    open: fn() -> HostPasteboard,
    /// The chunk stream not read yet, and what is still to come of a chunk.
    chunks: Vec<u8>,
    chunk_left: usize,
    message: Vec<u8>,
    messages: VecDeque<Incoming>,
    /// Only log recovery after a warning, not every clipboard change.
    warned: bool,
    /// Bytes of a message over the limit still to come.
    skip: usize,
    greeted: bool,
    /// The agent answered that it can do what `OUR_CAPS` says.
    agent_ready: bool,
    /// What was copied on the Mac, while that is the newest copy.
    mac_text: Option<String>,
    /// Linux was asked for its newest copy.
    asked: bool,
}

impl SpiceClipboard {
    pub fn from_env() -> Self {
        // The app empties the control file at each start, so what it says is
        // newer than the launch options, which a restart of Linux uses again.
        let ctl = std::env::var(CTL_ENV).ok().and_then(|path| std::fs::read(path).ok()).unwrap_or_default();
        let on = last_switch(&String::from_utf8_lossy(&ctl)).unwrap_or(env_flag(CLIPSYNC_ENV));
        SHARED.store(on, Ordering::Release);
        Self::new(|| HostPasteboard::spawn(HOST_PASTEBOARD_POLL_MS))
    }

    fn new(open: fn() -> HostPasteboard) -> Self {
        Self {
            pasteboard: None,
            open,
            chunks: Vec::new(),
            chunk_left: 0,
            message: Vec::new(),
            messages: VecDeque::new(),
            warned: false,
            skip: 0,
            greeted: false,
            agent_ready: false,
            mac_text: None,
            asked: false,
        }
    }

    fn agent_gone(&mut self) {
        self.chunks.clear();
        self.chunk_left = 0;
        self.message.clear();
        self.messages.clear();
        self.skip = 0;
        self.agent_ready = false;
        self.asked = false;
    }

    /// Guest bytes. A chunk may be as long as a whole message, so its bytes are
    /// taken as they come.
    fn read_chunks(&mut self) {
        let chunks = std::mem::take(&mut self.chunks);
        let mut rest = &chunks[..];
        loop {
            if self.chunk_left == 0 {
                let (Some(port), Some(size)) = (word(rest, 0), word(rest, 1)) else {
                    break;
                };
                if !matches!(port, CLIENT_PORT | SERVER_PORT) {
                    return self.start_over();
                }
                self.chunk_left = size as usize;
                rest = &rest[8..];
            }
            let (now, later) = rest.split_at(self.chunk_left.min(rest.len()));
            if now.is_empty() && later.is_empty() {
                break;
            }
            rest = later;
            self.chunk_left -= now.len();
            let skipped = self.skip.min(now.len());
            self.skip -= skipped;
            self.message.extend_from_slice(&now[skipped..]);
            if !self.take_messages() {
                return self.start_over();
            }
        }
        self.chunks = rest.to_vec();
    }

    /// A resume in the middle of a message: the start of it is gone. The agent
    /// is asked again what it can do, and its next write is read from its start.
    fn start_over(&mut self) {
        self.agent_gone();
        self.greeted = false;
    }

    /// Each length is checked against the limit here. False: not a message.
    fn take_messages(&mut self) -> bool {
        let mut rest = &self.message[..];
        while let (Some(protocol), Some(kind), Some(size)) = (word(rest, 0), word(rest, 1), word(rest, 4)) {
            if protocol != PROTOCOL {
                return false;
            }
            let size = size as usize;
            let end = MESSAGE_HEADER + size;
            if size > GUEST_CLIP_MAX_BYTES + 8 {
                // Only the selection and format matter. Keep the refusal in order with GRABs
                // and other replies, even when the header straddles two device writes.
                if kind == CLIPBOARD {
                    if rest.len() < MESSAGE_HEADER + 8 {
                        break;
                    }
                    let data = &rest[MESSAGE_HEADER..];
                    if data[0] == 0 && word(data, 1) == Some(UTF8_TEXT) {
                        self.messages.push_back(Incoming::OversizedText);
                    }
                }
                let have = rest.len().min(end);
                rest = &rest[have..];
                self.skip = end - have;
                continue;
            }
            if rest.len() < end {
                break;
            }
            self.messages.push_back(Incoming::Message(kind, rest[MESSAGE_HEADER..end].to_vec()));
            rest = &rest[end..];
        }
        let taken = self.message.len() - rest.len();
        self.message.drain(..taken);
        true
    }

    fn clear_warning(&mut self) {
        if std::mem::take(&mut self.warned) {
            println!("BVAGENT CLIPSYNC linux-text resumed");
        }
    }

    fn offer(&self, send: &mut dyn FnMut(&[u8])) {
        if self.agent_ready {
            match self.mac_text {
                Some(_) => message(send, CLIPBOARD_GRAB, &words(&[0, UTF8_TEXT])),
                None => message(send, CLIPBOARD_RELEASE, &words(&[0])),
            }
        }
    }

    /// True when it was a question, now answered.
    fn handle(&mut self, kind: u32, data: &[u8], send: &mut dyn FnMut(&[u8])) -> bool {
        if kind == ANNOUNCE_CAPABILITIES {
            self.agent_ready = word(data, 1).is_some_and(|caps| caps & OUR_CAPS == OUR_CAPS);
            let asks = word(data, 0) != Some(0);
            if asks {
                message(send, ANNOUNCE_CAPABILITIES, &words(&[0, OUR_CAPS]));
            }
            if self.mac_text.is_some() {
                self.offer(send);
            }
            return asks;
        }
        let Some(pasteboard) = &self.pasteboard else {
            return false;
        };
        // Another selection than the clipboard.
        if data.len() < 4 || data[0] != 0 {
            return false;
        }
        match kind {
            CLIPBOARD_GRAB => {
                self.mac_text = None;
                self.asked = data[4..].chunks_exact(4).any(|format| word(format, 0) == Some(UTF8_TEXT));
                if self.asked {
                    message(send, CLIPBOARD_REQUEST, &words(&[0, UTF8_TEXT]));
                }
            }
            CLIPBOARD if word(data, 1) == Some(UTF8_TEXT) && std::mem::take(&mut self.asked) => {
                if let Ok(text) = std::str::from_utf8(&data[8..]) {
                    if !text.is_empty() {
                        pasteboard.set(text.to_string());
                        self.clear_warning();
                    }
                }
            }
            CLIPBOARD_REQUEST => {
                let text = self.mac_text.as_deref().filter(|_| word(data, 1) == Some(UTF8_TEXT));
                let format = if text.is_some() { UTF8_TEXT } else { NO_DATA };
                let mut reply = words(&[0, format]);
                reply.extend_from_slice(text.unwrap_or_default().as_bytes());
                message(send, CLIPBOARD, &reply);
                return true;
            }
            _ => {}
        }
        false
    }
}

fn last_switch(ctl: &str) -> Option<bool> {
    ctl.lines().rev().find_map(|line| match line.trim() {
        "BVCLIPSYNC on" => Some(true),
        "BVCLIPSYNC off" => Some(false),
        _ => None,
    })
}

fn word(bytes: &[u8], index: usize) -> Option<u32> {
    let bytes = bytes.get(index * 4..index * 4 + 4)?;
    Some(u32::from_le_bytes(bytes.try_into().ok()?))
}

fn words(words: &[u32]) -> Vec<u8> {
    words.iter().flat_map(|word| word.to_le_bytes()).collect()
}

fn message(send: &mut dyn FnMut(&[u8]), kind: u32, data: &[u8]) {
    // The two words between type and size are the unused `opaque`.
    let mut whole = words(&[PROTOCOL, kind, 0, 0, data.len() as u32]);
    whole.extend_from_slice(data);
    for chunk in whole.chunks(CHUNK_MAX) {
        send(&words(&[CLIENT_PORT, chunk.len() as u32]));
        send(chunk);
    }
}

impl HostService for SpiceClipboard {
    /// The device's frames (clipboard_port.rs), always whole ones.
    fn take_inbound(&mut self, rx: &mut Vec<u8>) -> usize {
        // The rest waits, and holds the guest back, until these are handled.
        if !self.messages.is_empty() {
            return 0;
        }
        let taken = rx.len();
        let mut rest = &rx[..];
        while let Some(len) = word(rest, 0) {
            let (frame, after) = rest[4..].split_at(len as usize);
            rest = after;
            if frame.is_empty() {
                self.agent_gone();
            } else {
                self.chunks.extend_from_slice(frame);
                self.read_chunks();
            }
        }
        rx.clear();
        taken
    }

    fn advance(&mut self, _now: Instant, send: &mut dyn FnMut(&[u8])) {
        // An agent that was running before a resume says what it can do only when asked.
        if !std::mem::replace(&mut self.greeted, true) {
            message(send, ANNOUNCE_CAPABILITIES, &words(&[1, OUR_CAPS]));
        }
        let shared = SHARED.load(Ordering::Acquire);
        if shared != self.pasteboard.is_some() {
            self.pasteboard = shared.then(self.open);
            self.asked = false;
            self.warned = false;
            if self.mac_text.take().is_some() {
                self.offer(send);
            }
        }
        while let Some(clip) = self.pasteboard.as_ref().and_then(HostPasteboard::try_changed_clip) {
            let text = clip.text.filter(|text| {
                if text.len() > GUEST_CLIP_MAX_BYTES {
                    self.warned = true;
                    println!("BVAGENT CLIPSYNC linux-text too-large from=host");
                    return false;
                }
                self.clear_warning();
                true
            });
            self.asked = false;
            if text.is_some() || self.mac_text.is_some() {
                self.mac_text = text;
                self.offer(send);
            }
        }
        // An answer may be all the text there is, so one at a time: sending it
        // brings the next step.
        while let Some(incoming) = self.messages.pop_front() {
            match incoming {
                Incoming::Message(kind, data) => {
                    if self.handle(kind, &data, send) {
                        break;
                    }
                }
                Incoming::OversizedText => {
                    if std::mem::take(&mut self.asked) {
                        self.warned = true;
                        println!("BVAGENT CLIPSYNC linux-text too-large from=guest");
                    }
                }
            }
        }
    }

    fn note_vm_pause(&mut self, _paused: Duration) {}
}

#[cfg(test)]
#[path = "spice_clipboard_tests.rs"]
mod tests;
