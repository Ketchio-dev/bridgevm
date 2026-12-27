//! Fixed-capacity stereo frames from one producer to one consumer, neither of
//! which waits, locks or allocates.

use std::sync::atomic::{AtomicBool, AtomicU32, AtomicUsize, Ordering};

use super::hda_audio_queue::FRAME_BYTES;

pub(super) struct AtomicPcmRing {
    slots: Box<[AtomicU32]>,
    capacity_frames: usize,
    mask: usize,
    head: AtomicUsize,
    tail: AtomicUsize,
    consuming: AtomicBool,
}

impl AtomicPcmRing {
    pub(super) fn new(capacity_bytes: usize) -> Self {
        let capacity_frames = capacity_bytes / FRAME_BYTES;
        // A power-of-two mask divides the usize counter period, including wrap.
        let slots = capacity_frames.max(1).next_power_of_two();
        Self {
            slots: (0..slots).map(|_| AtomicU32::new(0)).collect(),
            capacity_frames,
            mask: slots - 1,
            head: AtomicUsize::new(0),
            tail: AtomicUsize::new(0),
            consuming: AtomicBool::new(false),
        }
    }

    /// Append `first` then `second`, whole frames together, all or nothing.
    /// Only the one producer calls this.
    pub(super) fn publish(&self, first: &[u8], second: &[u8]) -> bool {
        let frames = (first.len() + second.len()) / FRAME_BYTES;
        debug_assert_eq!((first.len() + second.len()) % FRAME_BYTES, 0);
        let head = self.head.load(Ordering::Relaxed);
        let used = head.wrapping_sub(self.tail.load(Ordering::Acquire));
        if frames > self.capacity_frames.saturating_sub(used) {
            return false;
        }
        let mut bytes = first.iter().chain(second).copied();
        for frame in 0..frames {
            let word = u32::from_le_bytes(std::array::from_fn(|_| bytes.next().unwrap_or(0)));
            self.slots[head.wrapping_add(frame) & self.mask].store(word, Ordering::Relaxed);
        }
        // Publishes every frame of the batch together, after all slot stores.
        self.head
            .store(head.wrapping_add(frames), Ordering::Release);
        true
    }

    /// Next frame to publish, excluding writes that didn't fit.
    pub(super) fn write_position(&self) -> usize {
        self.head.load(Ordering::Relaxed)
    }

    /// The bytes buffered, as the producer sees them.
    pub(super) fn len(&self) -> usize {
        let head = self.head.load(Ordering::Relaxed);
        head.wrapping_sub(self.tail.load(Ordering::Acquire)) * FRAME_BYTES
    }

    /// The one read cursor over what is published now, or `None` while another
    /// holder has it.
    pub(super) fn try_consumer(&self) -> Option<Consumer<'_>> {
        self.consuming
            .compare_exchange(false, true, Ordering::Acquire, Ordering::Relaxed)
            .ok()?;
        let cursor = self.tail.load(Ordering::Relaxed);
        let published = self.head.load(Ordering::Acquire);
        Some(Consumer {
            ring: self,
            cursor,
            published,
        })
    }
}

pub(super) struct Consumer<'a> {
    ring: &'a AtomicPcmRing,
    cursor: usize,
    published: usize,
}

impl Consumer<'_> {
    pub(super) fn len(&self) -> usize {
        self.published.wrapping_sub(self.cursor) * FRAME_BYTES
    }

    pub(super) fn read_position(&self) -> usize {
        self.cursor
    }

    pub(super) fn is_empty(&self) -> bool {
        self.len() == 0
    }

    /// Drops the oldest `bytes` (whole frames, at most what is buffered).
    pub(super) fn discard(&mut self, bytes: usize) {
        self.advance(bytes.min(self.len()) / FRAME_BYTES);
    }

    /// Copies the oldest frames out; the bytes copied.
    pub(super) fn drain_into(&mut self, destination: &mut [u8]) -> usize {
        let frames = self.len().min(destination.len()) / FRAME_BYTES;
        for (i, chunk) in destination
            .chunks_exact_mut(FRAME_BYTES)
            .take(frames)
            .enumerate()
        {
            let slot = &self.ring.slots[self.cursor.wrapping_add(i) & self.ring.mask];
            chunk.copy_from_slice(&slot.load(Ordering::Relaxed).to_le_bytes());
        }
        self.advance(frames);
        frames * FRAME_BYTES
    }

    /// Hands the slots back to the producer, after they were read.
    fn advance(&mut self, frames: usize) {
        self.cursor = self.cursor.wrapping_add(frames);
        self.ring.tail.store(self.cursor, Ordering::Release);
    }
}

impl Drop for Consumer<'_> {
    fn drop(&mut self) {
        self.ring.consuming.store(false, Ordering::Release);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_batch_is_published_whole_or_not_at_all() {
        let ring = AtomicPcmRing::new(12); // Three frames in four slots.
        assert!(ring.publish(&[1, 2, 3], &[4, 5, 6, 7, 8]));
        assert!(!ring.publish(&[9; 8], &[]), "only one frame fits");
        let mut consumer = ring.try_consumer().unwrap();
        assert!(ring.try_consumer().is_none(), "one consumer at a time");
        let mut out = [0xee; 6];
        assert_eq!(consumer.drain_into(&mut out), 4);
        assert_eq!(out, [1, 2, 3, 4, 0xee, 0xee]);
        // The consumer keeps to what was published when it began.
        assert!(ring.publish(&[9, 10, 11, 12], &[]));
        assert_eq!(consumer.len(), 4);
        drop(consumer);
        assert_eq!(ring.try_consumer().unwrap().len(), 8);
    }

    #[test]
    fn frames_stay_in_order_as_the_counters_wrap() {
        let ring = AtomicPcmRing::new(12);
        ring.head.store(usize::MAX - 1, Ordering::Relaxed);
        ring.tail.store(usize::MAX - 1, Ordering::Relaxed);
        for first in (0..60).step_by(12) {
            let batch: Vec<u8> = (first..first + 12).collect();
            assert!(ring.publish(&batch, &[]));
            assert!(!ring.publish(&[0; 4], &[]));
            let mut out = [0; 12];
            assert_eq!(ring.try_consumer().unwrap().drain_into(&mut out), 12);
            assert_eq!(out[..], batch);
        }
    }
}
