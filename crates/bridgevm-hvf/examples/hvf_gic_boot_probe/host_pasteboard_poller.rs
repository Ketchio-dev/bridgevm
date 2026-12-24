//! Pasteboard observation and self-write suppression without native API access.

use super::{host_files, host_image, HostClip, PasteboardBackend};
use crate::agent_console::share_sync::composed;
use std::path::PathBuf;

/// Ticks to keep reading a pasteboard that a new changeCount showed empty: a
/// Mac copy is clearContents (which moves changeCount) and then the write
/// (which does not), so a tick between the two sees nothing, and the copy
/// never shows up as a change. About 3 s at the 100 ms poll.
pub(super) const EMPTY_REREADS: u8 = 30;

/// Pure poll/suppress state machine, generic over the backend for testability.
pub struct Poller {
    last_count: i64,
    last_seen: Option<String>,
    /// The files apply_set_files put on the pasteboard (composed): never a Mac copy.
    own_files: Vec<PathBuf>,
    pub(super) observed_suppressed_change: bool,
    /// Also read the pasteboard's image: the guest agent advertised IMAGE_PNG.
    pub(super) images: bool,
    /// Also read the pasteboard's HTML: the guest agent advertised CF_HTML.
    pub(super) html: bool,
    /// Also read the pasteboard's file URLs: the agent advertised CLIPSETFILES.
    pub(super) files: bool,
    /// Reads left for a copy that may still be between clear and write.
    pub(super) empty_rereads: u8,
    /// The last read found content, so a clear that stays empty is reported.
    held: bool,
}

impl Poller {
    pub fn new() -> Self {
        Self {
            // -1 sentinel: the first on_tick always reads the pasteboard, so
            // startup content is emitted once (host wins at startup).
            last_count: -1,
            last_seen: None,
            own_files: Vec::new(),
            observed_suppressed_change: false,
            images: false,
            html: false,
            files: false,
            empty_rereads: 0,
            held: false,
        }
    }

    /// One poll step: Some(text) iff the pasteboard changed externally to a
    /// non-empty text, the same text copied again too.
    #[cfg(test)]
    pub fn on_tick<B: PasteboardBackend>(&mut self, backend: &mut B) -> Option<String> {
        self.on_tick_clip(backend).and_then(|clip| clip.text)
    }

    /// One poll step: the change iff the pasteboard changed externally to a
    /// non-empty text or (images on) an image, or was cleared (an empty clip).
    /// Our own writes never come back.
    pub fn on_tick_clip<B: PasteboardBackend>(&mut self, backend: &mut B) -> Option<HostClip> {
        self.observe(backend, false)
    }

    pub(super) fn report_current<B: PasteboardBackend>(
        &mut self,
        backend: &mut B,
    ) -> Option<HostClip> {
        self.observe(backend, true)
    }

    #[cfg(test)]
    pub(super) fn report_images_on<B: PasteboardBackend>(
        &mut self,
        backend: &mut B,
    ) -> Option<HostClip> {
        self.report_formats_on(backend, true, self.html, self.files)
    }

    /// Images, rich text or file copies were just switched on: report the
    /// current content once when it holds what is now read, so a Mac image,
    /// rich or file copy reaches the guest the way startup text does. A text
    /// change this read happens to see is reported as on a tick.
    pub(super) fn report_formats_on<B: PasteboardBackend>(
        &mut self,
        backend: &mut B,
        images: bool,
        html: bool,
        files: bool,
    ) -> Option<HostClip> {
        if !images {
            self.images_off();
        }
        if !html {
            self.rich_text_off();
        }
        if !files {
            self.file_copies_off();
        }
        (self.images, self.html, self.files) = (images, html, files);
        let seen = self.last_seen.clone();
        let clip = self.observe(backend, true)?;
        (clip.image.is_some() || clip.html.is_some() || clip.files.is_some() || clip.text != seen).then_some(clip)
    }

    pub(super) fn images_off(&mut self) {
        self.images = false;
    }

    pub(super) fn rich_text_off(&mut self) {
        self.html = false;
    }

    pub(super) fn file_copies_off(&mut self) {
        self.files = false;
    }

    fn observe<B: PasteboardBackend>(&mut self, backend: &mut B, force: bool) -> Option<HostClip> {
        self.observed_suppressed_change = false;
        let count = backend.change_count();
        let new_count = count != self.last_count;
        if !force && !new_count {
            if self.empty_rereads == 0 {
                return None;
            }
            self.empty_rereads -= 1;
        }
        let changed = self.last_count != -1 && new_count;
        self.last_count = count;
        // Composed (NFC): Windows shows the decomposed Korean of a Finder name or a PDF as loose jamo.
        let text = backend.get_string().filter(|text| !text.is_empty()).map(|text| composed(&text).into_owned());
        // A Finder copy: its files, with its names as text. Our own set_files is no copy.
        let urls = if self.files { backend.get_files() } else { Vec::new() };
        let files = if urls.is_empty() || urls == self.own_files { None } else { host_files(&urls) };
        // The files win over the copy's icon.
        let image = if self.images && files.is_none() {
            backend.get_image().and_then(host_image)
        } else {
            None
        };
        // Rich text rides with its text, never with an image (which keeps its own path).
        let html = if self.html && text.is_some() && image.is_none() && files.is_none() {
            backend.get_html().filter(|html| !html.trim().is_empty()).map(|html| composed(&html).into_owned())
        } else {
            None
        };
        if text.is_none() && image.is_none() && files.is_none() {
            if new_count {
                self.empty_rereads = EMPTY_REREADS;
            }
            // A changed owner is newer even when no transferable content exists.
            self.last_seen = None;
            self.observed_suppressed_change = changed && !force;
            // Still empty when the re-reads end: a clear (a password manager's, say), reported
            // once. Never at startup, nor for a pasteboard that was empty already.
            let cleared = !force && self.empty_rereads == 0 && std::mem::take(&mut self.held);
            return cleared.then(HostClip::default);
        }
        self.empty_rereads = 0;
        self.held = true;
        // Every Mac copy is reported, the same content copied again too: a copy
        // Windows refused or lost goes again. clip_sync.rs skips what Windows
        // already holds (ClipBaseline::holds).
        self.last_seen = text.clone();
        Some(HostClip { text, image, html, files })
    }
}

#[path = "host_pasteboard_write.rs"]
mod write;
