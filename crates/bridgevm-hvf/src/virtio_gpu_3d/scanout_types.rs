//! Plain scanout types shared by renderer implementations.

use std::sync::mpsc::{sync_channel, Receiver, TryRecvError};

/// Resource-space box read into tightly packed rows starting at output byte zero.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ScanoutSource {
    pub x: u32,
    pub y: u32,
    pub width: u32,
    pub height: u32,
}

impl ScanoutSource {
    pub fn origin(width: u32, height: u32) -> Self {
        Self {
            x: 0,
            y: 0,
            width,
            height,
        }
    }

    pub(super) fn fits(self, width: u32, height: u32) -> bool {
        self.x
            .checked_add(self.width)
            .is_some_and(|end| end <= width)
            && self
                .y
                .checked_add(self.height)
                .is_some_and(|end| end <= height)
    }
}

/// A read of a scanout by the renderer, which owns the pixels until it answers
/// with them and whether they are valid.
#[derive(Debug)]
pub struct ScanoutRead {
    answer: Receiver<(bool, Vec<u8>)>,
}

impl ScanoutRead {
    pub fn new(answer: Receiver<(bool, Vec<u8>)>) -> Self {
        Self { answer }
    }

    pub fn done(ok: bool, pixels: Vec<u8>) -> Self {
        let (send, answer) = sync_channel(1);
        let _ = send.send((ok, pixels));
        Self { answer }
    }

    /// `Empty` while the renderer works on it, `Disconnected` if it died.
    pub fn answer(&self) -> Result<(bool, Vec<u8>), TryRecvError> {
        self.answer.try_recv()
    }
}
