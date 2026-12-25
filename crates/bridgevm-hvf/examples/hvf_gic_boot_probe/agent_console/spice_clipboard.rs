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

const CLIENT_PORT: u32 = 1;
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

pub struct SpiceClipboard {
    pasteboard: Option<HostPasteboard>,
    open: fn() -> HostPasteboard,
    /// The chunk stream, and the message it carries.
    chunks: Vec<u8>,
    message: Vec<u8>,
    messages: Vec<(u32, Vec<u8>)>,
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
        SHARED.store(env_flag(CLIPSYNC_ENV), Ordering::Release);
        Self::new(|| HostPasteboard::spawn(HOST_PASTEBOARD_POLL_MS))
    }

    fn new(open: fn() -> HostPasteboard) -> Self {
        Self {
            pasteboard: None,
            open,
            chunks: Vec::new(),
            message: Vec::new(),
            messages: Vec::new(),
            skip: 0,
            greeted: false,
            agent_ready: false,
            mac_text: None,
            asked: false,
        }
    }

    fn agent_gone(&mut self) {
        self.chunks.clear();
        self.message.clear();
        self.messages.clear();
        self.skip = 0;
        self.agent_ready = false;
        self.asked = false;
    }

    /// Guest bytes: each length is checked against the limits here.
    fn read_chunks(&mut self) {
        let mut at = 0;
        while let Some(size) = word(&self.chunks[at..], 1) {
            let size = size as usize;
            if size > CHUNK_MAX {
                return self.agent_gone();
            }
            let Some(chunk) = self.chunks.get(at + 8..at + 8 + size) else {
                break;
            };
            at += 8 + size;
            let skipped = self.skip.min(size);
            self.skip -= skipped;
            self.message.extend_from_slice(&chunk[skipped..]);
            self.take_messages();
        }
        self.chunks.drain(..at);
    }

    fn take_messages(&mut self) {
        while let (Some(kind), Some(size)) = (word(&self.message, 1), word(&self.message, 4)) {
            let size = size as usize;
            let end = MESSAGE_HEADER + size;
            if size > GUEST_CLIP_MAX_BYTES + 8 {
                let have = self.message.len().min(end);
                self.message.drain(..have);
                self.skip = end - have;
                println!("BVAGENT CLIP from Linux skipped: {size} bytes");
                continue;
            }
            if self.message.len() < end {
                return;
            }
            let data = self.message[MESSAGE_HEADER..end].to_vec();
            self.message.drain(..end);
            self.messages.push((kind, data));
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

    fn handle(&mut self, kind: u32, data: &[u8], send: &mut dyn FnMut(&[u8])) {
        if kind == ANNOUNCE_CAPABILITIES {
            self.agent_ready = word(data, 1).is_some_and(|caps| caps & OUR_CAPS == OUR_CAPS);
            if word(data, 0) != Some(0) {
                message(send, ANNOUNCE_CAPABILITIES, &words(&[0, OUR_CAPS]));
            }
            if self.mac_text.is_some() {
                self.offer(send);
            }
            return;
        }
        let Some(pasteboard) = &self.pasteboard else {
            return;
        };
        // Another selection than the clipboard.
        if data.len() < 4 || data[0] != 0 {
            return;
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
                    }
                }
            }
            CLIPBOARD_REQUEST => {
                let text = self.mac_text.as_deref().filter(|_| word(data, 1) == Some(UTF8_TEXT));
                let format = if text.is_some() { UTF8_TEXT } else { NO_DATA };
                let mut reply = words(&[0, format]);
                reply.extend_from_slice(text.unwrap_or_default().as_bytes());
                message(send, CLIPBOARD, &reply);
            }
            _ => {}
        }
    }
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
            if self.mac_text.take().is_some() {
                self.offer(send);
            }
        }
        while let Some(clip) = self.pasteboard.as_ref().and_then(HostPasteboard::try_changed_clip) {
            let text = clip.text.filter(|text| text.len() <= GUEST_CLIP_MAX_BYTES);
            self.asked = false;
            if text.is_some() || self.mac_text.is_some() {
                self.mac_text = text;
                self.offer(send);
            }
        }
        for (kind, data) in std::mem::take(&mut self.messages) {
            self.handle(kind, &data, send);
        }
    }

    fn note_vm_pause(&mut self, _paused: Duration) {}
}

#[cfg(test)]
#[path = "spice_clipboard_tests.rs"]
mod tests;
