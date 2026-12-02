//! Frame requests in the BVFB header: how a reader asks a writer for a frame.
//!
//! The header stays version 1. These words use previously reserved bytes:
//!
//! - bytes 32..40, the request: a little-endian u64 written only by the reader,
//!   with `pwrite`. Display ticks offer requests, coalescing to the latest when
//!   a previous write is busy. It is the reader's
//!   `CLOCK_UPTIME_RAW` time in nanoseconds, so a writer on the same host can
//!   tell both that a new request came and how long ago it was posted.
//! - bytes 40..44, the marker: [`FRAME_REQUEST_MARKER`] as a little-endian
//!   u32, set while the newest frame is from a writer watching for requests
//!   (ramfb). Other writers, including virtio-gpu, publish with a zero marker.
//!   A reader posts nothing until it sees the marker, so older writers keep
//!   their own cadence.

use std::fs::File;
use std::sync::atomic::{AtomicU64, Ordering};

use super::DisplayFramebuffer;

/// Byte offset of the reader's request word.
pub const FRAME_REQUEST_OFFSET: usize = 32;
/// Byte offset of the writer's marker word.
pub const FRAME_REQUEST_MARKER_OFFSET: usize = 40;
/// "BREQ" in file byte order.
pub const FRAME_REQUEST_MARKER: u32 = 0x5145_5242;

impl DisplayFramebuffer {
    /// Duplicate the already-open file for watching its inode, rather than its path.
    pub fn frame_request_file(&self) -> Option<File> {
        self.sink.frame_request_file()
    }

    /// After installing a watch, register this writer as answering requests.
    /// False before the first publish maps the file. The marker is set only
    /// when this writer owns the newest frame, and cleared when it drops or
    /// another writer takes over.
    pub fn accept_frame_requests(&mut self) -> bool {
        self.sink.accept_frame_requests()
    }

    /// The reader's latest request word, 0 when it never posted one; `None`
    /// before the first publish has mapped the file.
    pub fn frame_request(&self) -> Option<u64> {
        if self.sink.map.is_null() {
            return None;
        }
        // SAFETY: mmap is page-aligned; the request is an aligned word within the header.
        let request = unsafe { &*(self.sink.map.add(FRAME_REQUEST_OFFSET) as *const AtomicU64) };
        Some(u64::from_le(request.load(Ordering::Acquire)))
    }
}

#[cfg(test)]
#[path = "display_fb_requests_tests.rs"]
mod tests;
