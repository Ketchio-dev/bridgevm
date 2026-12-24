//! A UDP datagram over the guest's MTU arrives as IPv4 fragments (a VPN's certificate exchange,
//! say) and reaches the host whole.

use super::super::*;
use super::helpers::*;
use crate::virtio_net::NetBackend;
use std::net::{Ipv4Addr as StdIpv4Addr, UdpSocket};
use std::time::{Duration, Instant};

const LOOPBACK: Ipv4Addr = [127, 0, 0, 1];

fn fragments(port: u16, id: u16, payload: &[u8]) -> Vec<Vec<u8>> {
    fragment_ipv4_frame(&udp_guest_frame(LOOPBACK, port, 53_000, payload), id)
}

fn payload(len: usize) -> Vec<u8> {
    (0..len).map(|at| (at % 251) as u8).collect()
}

fn nat() -> NatBackend<HostSocketOutboundIpv4Handler> {
    NatBackend::with_outbound_handler(HostSocketOutboundIpv4Handler::with_dns_resolver(
        StdIpv4Addr::LOCALHOST,
    ))
}

#[test]
fn a_fragmented_datagram_reaches_the_host_whole_in_any_order() {
    let Ok(server) = UdpSocket::bind("127.0.0.1:0") else {
        return;
    };
    server
        .set_read_timeout(Some(Duration::from_secs(2)))
        .unwrap();
    let port = server.local_addr().unwrap().port();
    let mut nat = nat();
    let mut received = vec![0; 65_535];
    // The last is over macOS's default limit for one datagram.
    for (id, len) in [(1, 1473), (2, 4000), (3, 40_000)] {
        let data = payload(len);
        let mut parts = fragments(port, id, &data);
        parts.reverse();
        parts.insert(1, parts[0].clone()); // a repeat changes nothing
        for part in &parts {
            nat.transmit(part);
        }
        let got = server.recv(&mut received).expect("no datagram");
        assert!(received[..got] == data, "{len}: {got} bytes");
    }
    assert_eq!(nat.stats().udp_datagrams, 3);
    assert_eq!(nat.stats().dropped_ipv4_fragments, 0);
}

/// Feeds fragments straight in: (destination, id, offset, more, length).
fn feed(
    waiting: &mut UdpFragments,
    now: Instant,
    dropped: &mut u64,
    (dst, id, start, more, len): (u8, u16, u16, bool, usize),
) -> Option<Vec<u8>> {
    let payload = vec![id as u8; len];
    let packet = Ipv4Packet {
        bytes: &[],
        header_len: 20,
        total_len: 20 + len,
        identification: id,
        flags_fragment: (start / 8) | if more { 0x2000 } else { 0 },
        ttl: 64,
        protocol: IPV4_PROTOCOL_UDP,
        src: GUEST_IP,
        dst: [203, 0, 113, dst],
        payload: &payload,
    };
    waiting.push(&packet, now, dropped)
}

#[test]
fn what_an_incomplete_datagram_holds_is_bounded() {
    let start = Instant::now();
    let (mut waiting, mut dropped) = (UdpFragments::default(), 0);
    let mut push = |now, part| {
        let whole = feed(&mut waiting, now, &mut dropped, part);
        (whole.map(|data| data.len()), dropped)
    };
    // One flow keeps four: its fifth gives up its first, not another flow's.
    assert_eq!(push(start, (9, 1, 0, true, 8)), (None, 0));
    for id in 1..=5 {
        assert_eq!(push(start, (1, id, 0, true, 8)), (None, u64::from(id / 5)));
    }
    assert_eq!(push(start, (9, 1, 8, false, 3)), (Some(11), 1));
    assert_eq!(push(start, (1, 2, 8, false, 3)), (Some(11), 1));
    // Sixteen in all: three to .1 wait, so the fourteenth more gives one up.
    for dst in 20..34 {
        push(start, (dst, 1, 0, true, 8));
    }
    assert_eq!(push(start, (1, 4, 8, false, 1)), (Some(9), 2));
    // Three seconds later the other fifteen are gone.
    let late = start + Duration::from_secs(3);
    assert_eq!(push(late, (20, 1, 8, false, 1)), (None, 17));
}

#[test]
fn fragments_that_do_not_fit_together_are_dropped() {
    for (parts, lost) in [
        // Overlapping, past the end, a second end, and an end before the data.
        (vec![(1, 1, 0, true, 16), (1, 1, 8, true, 16)], 2),
        (vec![(1, 1, 8, false, 8), (1, 1, 16, true, 8)], 2),
        (vec![(1, 1, 16, false, 8), (1, 1, 0, false, 8)], 2),
        (vec![(1, 1, 16, true, 8), (1, 1, 0, false, 8)], 2),
        // Empty, over 64 KiB, and a middle part that is no multiple of eight.
        (vec![(1, 1, 8, true, 0)], 1),
        (vec![(1, 1, 65_528, false, 100)], 1),
        (vec![(1, 1, 0, true, 9)], 1),
    ] {
        let (mut waiting, mut dropped) = (UdpFragments::default(), 0);
        for &part in &parts {
            let whole = feed(&mut waiting, Instant::now(), &mut dropped, part);
            assert_eq!(whole, None, "{parts:?}");
        }
        assert_eq!(dropped, lost, "{parts:?}");
        assert_eq!(waiting, UdpFragments::default(), "{parts:?}");
    }
}
