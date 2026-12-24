//! Puts the guest's fragmented UDP datagrams back together: the host socket
//! takes whole ones. A VPN's certificate exchange or a large SIP message is
//! over the guest's 1500-byte MTU, and the NAT dropped each of its fragments.

use super::*;

use std::time::{Duration, Instant};

/// The guest's fragments come back to back; one that is missing was lost.
const TIMEOUT: Duration = Duration::from_secs(3);
/// Unfinished datagrams kept in all, and to one address so that a lossy flow
/// cannot push out the others. A datagram takes at most 64 KiB.
const MAX_DATAGRAMS: usize = 16;
const MAX_PER_DESTINATION: usize = 4;
/// The largest datagram is 45 fragments at the guest's MTU.
const MAX_FRAGMENTS: usize = 64;
const MAX_UDP_DATAGRAM: usize = u16::MAX as usize - 20;
const MORE_FRAGMENTS: u16 = 0x2000;
const OFFSET_MASK: u16 = 0x1fff;

#[derive(Debug, Clone, PartialEq, Eq)]
struct Partial {
    /// Source, destination and IP identification.
    key: (Ipv4Addr, Ipv4Addr, u16),
    started: Instant,
    data: Vec<u8>,
    /// Where each fragment begins and ends in `data`; none overlap.
    parts: Vec<(usize, usize)>,
    /// Known once the last fragment is here.
    len: Option<usize>,
}

#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub(crate) struct UdpFragments {
    /// Oldest first.
    partial: Vec<Partial>,
}

impl UdpFragments {
    /// Takes one fragment; returns its datagram once that is complete. Counts
    /// in `dropped` every fragment that will not reach the host.
    pub(crate) fn push(
        &mut self,
        packet: &Ipv4Packet<'_>,
        now: Instant,
        dropped: &mut u64,
    ) -> Option<Vec<u8>> {
        self.partial.retain(|partial| {
            let keep = now.saturating_duration_since(partial.started) < TIMEOUT;
            if !keep {
                *dropped += partial.parts.len() as u64;
            }
            keep
        });
        let start = usize::from(packet.flags_fragment & OFFSET_MASK) * 8;
        let end = start + packet.payload.len();
        let more = packet.flags_fragment & MORE_FRAGMENTS != 0;
        if start == end || end > MAX_UDP_DATAGRAM || (more && end % 8 != 0) {
            *dropped += 1;
            return None;
        }
        let key = (packet.src, packet.dst, packet.identification);
        let index = match self.partial.iter().position(|partial| partial.key == key) {
            Some(index) => index,
            None => {
                self.make_room(packet.dst, dropped);
                self.partial.push(Partial {
                    key,
                    started: now,
                    data: Vec::new(),
                    parts: Vec::new(),
                    len: None,
                });
                self.partial.len() - 1
            }
        };
        let partial = &mut self.partial[index];
        if partial.parts.contains(&(start, end)) {
            return None;
        }
        let fits = partial.parts.len() < MAX_FRAGMENTS
            && partial.parts.iter().all(|&(s, e)| end <= s || e <= start)
            && match partial.len {
                Some(len) => more && end <= len,
                None => more || partial.data.len() <= end,
            };
        if !fits {
            // Overlapping fragments: none of the datagram can be trusted (RFC 5722).
            *dropped += 1 + partial.parts.len() as u64;
            self.partial.remove(index);
            return None;
        }
        if partial.data.len() < end {
            partial.data.resize(end, 0);
        }
        partial.data[start..end].copy_from_slice(packet.payload);
        partial.parts.push((start, end));
        if !more {
            partial.len = Some(end);
        }
        let received: usize = partial.parts.iter().map(|(start, end)| end - start).sum();
        (partial.len == Some(received)).then(|| self.partial.remove(index).data)
    }

    /// Gives up the oldest datagram to `dst`, or of all, when that many wait.
    fn make_room(&mut self, dst: Ipv4Addr, dropped: &mut u64) {
        let to_dst = |partial: &Partial| partial.key.1 == dst;
        let oldest = if self.partial.iter().filter(|p| to_dst(p)).count() >= MAX_PER_DESTINATION {
            self.partial.iter().position(to_dst)
        } else {
            (self.partial.len() >= MAX_DATAGRAMS).then_some(0)
        };
        if let Some(oldest) = oldest {
            *dropped += self.partial.remove(oldest).parts.len() as u64;
        }
    }
}
