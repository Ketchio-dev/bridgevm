use super::*;
use crate::virtio_net::NetBackend;
use fake_guest::{connect_with, tick, HostNat, MSS};
use helpers::*;
use std::{
    collections::HashMap,
    io::Write,
    net::{Ipv4Addr as StdIpv4Addr, SocketAddr, SocketAddrV6, UdpSocket},
    path::Path,
};

mod dns_over_tcp;
mod dns_unreachable;
mod fake_guest;
mod flow_reclaim;
mod helpers;
mod host_wake_download;
mod idle_sweep;
mod ingress_policy;
mod large_udp_reply;
mod port_forward;
mod reply_bounds;
mod tcp_connect_failure;
mod tcp_download;
mod tcp_port_reuse;
mod tcp_readiness;
mod tcp_refusal_fixture;
mod tcp_reset_reasons;
mod tcp_socket_flags;
mod tcp_upload;
mod udp_fragments;

#[test]
fn the_resolvers_are_the_ipv4_nameservers_then_the_ipv6_ones() {
    let path = temp_resolv_path("contents");
    let server = |contents: &[u8]| {
        std::fs::write(&path, contents).unwrap();
        nameservers_from_path(&path)
    };
    let v4 = server(b"# generated\nnameserver 2001:db8::1\nnameserver 9.8.7.6\n");
    let v6_only = "[2001:db8::1]:53".parse().unwrap();
    assert_eq!(v4, [SocketAddr::from(([9, 8, 7, 6], 53)), v6_only]);
    let v6 = server(b"search example.net\nnameserver fe80::1%1\nnameserver 2001:db8::53\n");
    let link_local = "fe80::1".parse().unwrap();
    let second = "[2001:db8::53]:53".parse().unwrap();
    assert_eq!(v6, [SocketAddrV6::new(link_local, 53, 0, 1).into(), second]);
    assert_eq!(
        server(b"# no network\nsearch example.net\nnameserver\n"),
        []
    );
    assert_eq!(server(&[0xff, 0xfe]), []);
    let file = std::fs::File::create(&path).unwrap();
    file.set_len(512 << 20).unwrap();
    assert_eq!(nameservers_from_path(&path), [], "too large to read");
    std::fs::remove_file(&path).unwrap();
    let dns = DnsUpstream::from_resolv_conf(path);
    assert_eq!(dns.server, FALLBACK_DNS_SERVER);
    // macOS names the interface of a link-local server; the socket needs its index.
    #[cfg(target_os = "macos")]
    assert!(matches!(
        parse_nameserver("fe80::1%lo0"),
        Some(SocketAddr::V6(server)) if server.scope_id() != 0
    ));
    assert_eq!(parse_nameserver("fe80::1%bridgevm-no-such-if"), None);
}

/// configd replaces the file; a rename also gives it a new inode.
fn replace_resolv_conf(path: &Path, contents: &str) {
    let staged = path.with_extension("new");
    std::fs::write(&staged, contents).unwrap();
    std::fs::rename(&staged, path).unwrap();
}

#[test]
fn resolv_conf_is_rechecked_at_most_once_a_second_and_counts_real_changes() {
    let path = temp_resolv_path("recheck");
    std::fs::write(&path, "nameserver 192.0.2.1\n").unwrap();
    let first = SocketAddr::from(([192, 0, 2, 1], 53));
    let second = SocketAddr::from(([198, 51, 100, 7], 53));
    let mut dns = DnsUpstream::from_resolv_conf(path.clone());
    assert_eq!(dns.server_at(0), first);

    replace_resolv_conf(&path, "nameserver 198.51.100.7\n");
    assert_eq!(dns.server_at(RESOLV_CONF_RECHECK_MS - 1), first);
    assert_eq!(dns.server_at(RESOLV_CONF_RECHECK_MS), second);
    assert_eq!(dns.changes, 1);

    // A rewrite that keeps the server (a new search domain) is not a change.
    replace_resolv_conf(&path, "search example.net\nnameserver 198.51.100.7\n");
    assert_eq!(dns.server_at(2 * RESOLV_CONF_RECHECK_MS), second);
    assert_eq!(dns.changes, 1);

    // Network down: no nameserver, then no file, means 1.1.1.1 until one returns.
    replace_resolv_conf(&path, "search example.net\n");
    assert_eq!(
        dns.server_at(3 * RESOLV_CONF_RECHECK_MS),
        FALLBACK_DNS_SERVER
    );
    std::fs::remove_file(&path).unwrap();
    assert_eq!(
        dns.server_at(4 * RESOLV_CONF_RECHECK_MS),
        FALLBACK_DNS_SERVER
    );
    std::fs::write(&path, "nameserver 192.0.2.1\n").unwrap();
    assert_eq!(dns.server_at(5 * RESOLV_CONF_RECHECK_MS), first);
    let _ = std::fs::remove_file(&path);
    assert_eq!(dns.changes, 3);
}

/// With the Mac's first DNS server down, every name failed in the guest while the Mac used its second.
#[test]
fn guest_dns_moves_to_the_next_listed_server_only_after_two_unanswered_queries() {
    let path = temp_resolv_path("failover");
    let both = "nameserver 192.0.2.1\nnameserver 198.51.100.7\n";
    std::fs::write(&path, both).unwrap();
    let first = SocketAddr::from(([192, 0, 2, 1], 53));
    let second = SocketAddr::from(([198, 51, 100, 7], 53));
    let mut dns = DnsUpstream::from_resolv_conf(path.clone());

    // One lost query, then two sent together: the second has had no time to be answered.
    for ms in [0, 5_000, 5_001] {
        assert_eq!(dns.server_for_query(ms), first, "at {ms} ms");
    }
    // Any reply keeps the server.
    dns.replied(first);
    // As Windows retries: after one second, then another.
    for ms in [6_000, 7_000] {
        assert_eq!(dns.server_for_query(ms), first, "at {ms} ms");
    }
    assert!(!dns.on_last_server());
    assert_eq!(dns.server_for_query(8_000), second);
    assert!(dns.on_last_server());
    assert_eq!(dns.changes, 0, "no DNS flush in Windows");
    dns.replied(second);

    // Back to the first after a minute, and to the second again if it is still silent.
    let back = 8_000 + DNS_FIRST_AGAIN_MS;
    assert_eq!(dns.server_at(back - 1), second);
    assert_eq!(dns.server_at(back + RESOLV_CONF_RECHECK_MS), first);
    let again = back + RESOLV_CONF_RECHECK_MS;
    for (ms, server) in [(0, first), (1_000, first), (2_000, second)] {
        assert_eq!(dns.server_for_query(again + ms), server);
    }
    // A rewritten file starts at its first server; the same first server is no network change.
    replace_resolv_conf(&path, &format!("search example.net\n{both}"));
    let rewritten = again + 2_000 + RESOLV_CONF_RECHECK_MS;
    assert_eq!(dns.server_at(rewritten), first);
    assert_eq!(dns.changes, 0);

    // Queries lost long ago say nothing about the server now.
    for ms in [0, 1_000, 60_000] {
        assert_eq!(dns.server_for_query(rewritten + ms), first);
    }

    // With one server listed there is no other to try.
    replace_resolv_conf(&path, "nameserver 192.0.2.1\n");
    let only = rewritten + 70_000;
    for ms in [0, 1_000, 2_000, 4_000, 8_000] {
        assert_eq!(dns.server_for_query(only + ms), first);
    }
    assert_eq!(dns.changes, 0);
    let _ = std::fs::remove_file(&path);
}

/// The same through the NAT's sockets, with two servers on loopback.
#[test]
fn guest_queries_reach_the_second_server_when_the_first_never_replies() {
    let (Some(first), Some(second)) = (loopback_udp_socket(), loopback_udp_socket()) else {
        return;
    };
    let timeout = Some(std::time::Duration::from_secs(5));
    first.set_read_timeout(timeout).unwrap();
    let addresses = [first.local_addr().unwrap(), second.local_addr().unwrap()];
    let mut nat = NatBackend::with_outbound_handler(
        HostSocketOutboundIpv4Handler::with_dns_resolver(StdIpv4Addr::LOCALHOST),
    );
    nat.outbound_ipv4.dns.servers = addresses.to_vec();
    nat.outbound_ipv4.dns.server = addresses[0];
    let query = |nat: &mut NatBackend<HostSocketOutboundIpv4Handler>, port| {
        // One second later on the handler's clock.
        nat.outbound_ipv4.epoch -= std::time::Duration::from_secs(1);
        nat.transmit(&udp_guest_frame(DNS_IP, 53, port, b"query"));
        let flows = &nat.outbound_ipv4.udp_flows;
        let mut sent = flows.keys().filter(|key| key.guest_port == port);
        sent.next().unwrap().socket_dst
    };
    // Two unanswered queries, then a reply: whatever it says, the server is alive.
    assert_eq!(query(&mut nat, 53000), addresses[0]);
    assert_eq!(query(&mut nat, 53001), addresses[0]);
    let (_, peer) = first.recv_from(&mut [0; 64]).unwrap();
    first.send_to(b"SERVFAIL", peer).unwrap();
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    while nat.pending_receive_len() == 0 {
        assert!(std::time::Instant::now() < deadline, "no reply");
        nat.poll_host_sockets();
    }
    for (port, server) in [
        (53002, addresses[0]),
        (53003, addresses[0]),
        (53004, addresses[1]),
    ] {
        assert_eq!(query(&mut nat, port), server, "query from {port}");
    }
    assert_eq!(nat.stats().dns_server_changes, 0);
}

/// An answer over TCP shows the server is alive too.
#[test]
fn a_dns_answer_over_tcp_keeps_the_server() {
    let Some(upstream) = loopback_tcp_listener() else {
        return;
    };
    let address = upstream.local_addr().unwrap();
    let mut nat = NatBackend::with_outbound_handler(
        HostSocketOutboundIpv4Handler::with_dns_resolver(StdIpv4Addr::LOCALHOST),
    );
    let other = SocketAddr::from(([127, 0, 0, 1], 9));
    nat.outbound_ipv4.dns.servers = vec![address, other];
    nat.outbound_ipv4.dns.server = address;
    nat.transmit(&tcp_guest_frame(DNS_IP, 53, 49300, 1, 0, TCP_FLAG_SYN, &[]));
    nat.outbound_ipv4.dns.server_for_query(100);
    let (mut stream, _) = upstream.accept().unwrap();
    stream.write_all(b"answer").unwrap();
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    loop {
        assert!(std::time::Instant::now() < deadline, "no answer");
        nat.poll_host_sockets();
        let Some(frame) = nat.poll_receive() else {
            continue;
        };
        let (_, _, tcp) = parse_ipv4_tcp(&frame);
        if !tcp.payload.is_empty() {
            break;
        }
    }
    assert_eq!(nat.outbound_ipv4.dns.server_for_query(9_000), address);
}

#[test]
fn new_guest_dns_queries_follow_a_rewritten_resolv_conf() {
    // Loopback servers: the forwarded queries never leave the Mac.
    if UdpSocket::bind("[::1]:0").is_err() {
        return;
    }
    let path = temp_resolv_path("follow");
    std::fs::write(&path, "nameserver 127.0.0.1\n").unwrap();
    let mut backend =
        NatBackend::with_outbound_handler(HostSocketOutboundIpv4Handler::with_resolv_conf(&path));

    backend.transmit(&udp_guest_frame(DNS_IP, 53, 53000, b"before"));
    replace_resolv_conf(&path, "nameserver ::1\n");
    // With the recheck due (the once-a-second limit is tested above), the
    // socket poll notices the switch before any query: a name Windows cached
    // as failed sends none.
    backend.outbound_ipv4.dns.next_check_ms = 0;
    backend.poll_host_sockets();
    assert_eq!(backend.stats().dns_server_changes, 1);
    backend.transmit(&udp_guest_frame(DNS_IP, 53, 53001, b"after"));
    let _ = std::fs::remove_file(&path);

    let servers: HashMap<u16, SocketAddr> = backend
        .outbound_ipv4
        .udp_flows
        .iter()
        .map(|(key, flow)| {
            assert_eq!(key.public_dst, DNS_IP);
            let local = flow.socket.local_addr().unwrap();
            assert_eq!(local.is_ipv6(), key.socket_dst.is_ipv6());
            (key.guest_port, key.socket_dst)
        })
        .collect();
    assert_eq!(servers[&53000], SocketAddr::from(([127, 0, 0, 1], 53)));
    assert_eq!(servers[&53001], "[::1]:53".parse().unwrap());
    let stats = backend.stats();
    assert_eq!(stats.dns_server_changes, 1);
    assert_eq!(stats.dns_queries, 2);
}

#[test]
fn checksums_match_known_vectors() {
    let ipv4 = [
        0x45, 0x00, 0x00, 0x54, 0x00, 0x00, 0x40, 0x00, 0x40, 0x01, 0x00, 0x00, 0xc0, 0xa8, 0x00,
        0x01, 0xc0, 0xa8, 0x00, 0xc7,
    ];
    assert_eq!(internet_checksum(&ipv4), 0xb890);
    // More carries than fit in one u32, and a final high byte.
    let full = vec![0xff; 131_078];
    assert_eq!(internet_checksum(&full[1..]), 0x00ff);
    // An odd length, and a pseudo-header.
    let icmp = [
        8, 0, 0, 0, 0x12, 0x34, 0x00, 0x01, b'h', b'e', b'l', b'l', b'o',
    ];
    assert_eq!(internet_checksum(&icmp), 0xa1f8);
    let udp = [
        0x30, 0x39, 0x00, 0x35, 0x00, 0x0b, 0x00, 0x00, b'a', b'b', b'c',
    ];
    assert_eq!(
        udp_checksum([192, 0, 2, 1], [198, 51, 100, 2], &udp),
        0x1ed0
    );
}

#[test]
fn echo_requests_go_to_the_gateway_or_out_and_nothing_else_does() {
    let echo = [8, 0, 0, 0, 0x12, 0x34, 0, 1];
    let unreachable = [3, 0, 0, 0, 0, 0, 0, 0];
    for (dst, message, route) in [
        (GATEWAY_IP, &echo[..], IcmpEchoRoute::Gateway),
        ([1, 1, 1, 1], &echo, IcmpEchoRoute::External),
        ([10, 0, 2, 99], &echo, IcmpEchoRoute::Other),
        ([1, 1, 1, 1], &unreachable, IcmpEchoRoute::Other),
        (GATEWAY_IP, &echo[..7], IcmpEchoRoute::Other),
    ] {
        assert_eq!(classify_icmp_echo(dst, message), route);
    }
}

#[test]
fn a_host_echo_reply_gets_the_guests_identifier_with_or_without_its_ip_header() {
    let server = [1, 1, 1, 1];
    let icmp = [0, 0, 0, 0, 0xab, 0xcd, 0, 2, b'p', b'i', b'n', b'g'];
    let plain = build_ipv4_packet(server, GUEST_IP, IPV4_PROTOCOL_ICMP, &icmp);
    let mut with_options = plain[..20].to_vec();
    with_options[0] = 0x46;
    with_options.extend_from_slice(&[1, 2, 3, 4]);
    with_options.extend_from_slice(&icmp);
    let rewrite = |mut reply: Vec<u8>| {
        let reply = &mut reply[..];
        build_rewritten_icmp_echo_reply_frame(
            GUEST_MAC,
            GATEWAY_MAC,
            server,
            GUEST_IP,
            reply,
            0x1234,
        )
    };
    for reply in [icmp.to_vec(), plain.clone(), with_options] {
        let frame = rewrite(reply).unwrap();
        let eth = EthernetFrame::parse(&frame).unwrap();
        assert_eq!((eth.dst, eth.src), (GUEST_MAC, GATEWAY_MAC));
        let ip = Ipv4Packet::parse(eth.payload).unwrap();
        assert_eq!((ip.src, ip.dst), (server, GUEST_IP));
        assert_eq!(internet_checksum(&ip.bytes[..20]), 0);
        assert_eq!(ip.payload[4..], [0x12, 0x34, 0, 2, b'p', b'i', b'n', b'g']);
        assert_eq!(internet_checksum(ip.payload), 0);
    }
    assert_eq!(rewrite(plain[..27].to_vec()), None);
    assert_eq!(rewrite(vec![3; 8]), None);
}

#[test]
fn arp_answers_for_the_gateway_and_the_dns_address_only() {
    let mut backend = NatBackend::new();
    for ip in [GATEWAY_IP, DNS_IP] {
        backend.transmit(&arp_request(GUEST_MAC, GUEST_IP, ip));
        let reply = backend.poll_receive().unwrap();
        assert_eq!(reply.len(), 42);
        let eth = EthernetFrame::parse(&reply).unwrap();
        assert_eq!((eth.dst, eth.src), (GUEST_MAC, GATEWAY_MAC));
        assert_eq!(eth.ethertype, ETHERTYPE_ARP);
        assert_eq!(read_u16_be(eth.payload, 6), Some(ARP_OPCODE_REPLY));
        assert_eq!(read_array::<6>(eth.payload, 8), Some(GATEWAY_MAC));
        assert_eq!(read_array::<4>(eth.payload, 14), Some(ip));
        assert_eq!(read_array::<6>(eth.payload, 18), Some(GUEST_MAC));
        assert_eq!(read_array::<4>(eth.payload, 24), Some(GUEST_IP));
    }
    backend.transmit(&arp_request(GUEST_MAC, GUEST_IP, [10, 0, 2, 99]));
    assert!(backend.poll_receive().is_none());
}

#[test]
fn dhcp_discover_offer_and_request_ack_echo_xid_chaddr_and_options() {
    let mut backend = NatBackend::new();
    let discover_xid = [0xde, 0xad, 0xbe, 0xef];
    let request_xid = [0xca, 0xfe, 0xba, 0xbe];

    backend.transmit(&dhcp_frame(DHCP_DISCOVER, discover_xid, GUEST_MAC));
    let offer = backend.poll_receive().unwrap();
    assert_dhcp_reply(&offer, DHCP_OFFER, discover_xid, GUEST_MAC);

    backend.transmit(&dhcp_frame(DHCP_REQUEST, request_xid, GUEST_MAC));
    let ack = backend.poll_receive().unwrap();
    assert_dhcp_reply(&ack, DHCP_ACK, request_xid, GUEST_MAC);
    assert!(backend.poll_receive().is_none());
}

#[test]
fn the_gateway_answers_a_ping() {
    let mut backend = NatBackend::new();
    backend.transmit(&icmp_echo_request());
    let reply = backend.poll_receive().unwrap();
    assert!(backend.poll_receive().is_none());
    let ip = Ipv4Packet::parse(&reply[14..]).unwrap();
    assert_eq!((ip.src, ip.dst), (GATEWAY_IP, GUEST_IP));
    assert_eq!(ip.payload[..2], [0, 0]);
    assert_eq!(ip.payload[4..], *b"\x12\x34\x00\x01hello");
    assert_eq!(internet_checksum(ip.payload), 0);
}

#[test]
fn nat_stats_count_guest_frames_replies_and_lease() {
    let mut backend = NatBackend::new();
    backend.transmit(&arp_request(GUEST_MAC, GUEST_IP, GATEWAY_IP));
    backend.transmit(&dhcp_frame(DHCP_DISCOVER, [1, 2, 3, 4], GUEST_MAC));
    backend.transmit(&dhcp_frame(DHCP_REQUEST, [5, 6, 7, 8], GUEST_MAC));
    backend.transmit(&icmp_echo_request());
    backend.transmit(&udp_guest_frame(DNS_IP, 53, 53000, b"dns-query"));
    backend.transmit(&tcp_guest_frame(
        [127, 0, 0, 1],
        80,
        49152,
        0x1000,
        0,
        TCP_FLAG_SYN,
        &[],
    ));

    let stats = backend.stats();
    assert_eq!(stats.guest_frames, 6);
    assert_eq!(stats.arp_requests, 1);
    assert_eq!(stats.dhcp_discover, 1);
    assert_eq!(stats.dhcp_request, 1);
    assert_eq!(stats.icmp_echo, 1);
    assert_eq!(stats.dns_queries, 1);
    assert_eq!(stats.tcp_segments, 1);
    assert_eq!(stats.dhcp_lease_ip, GUEST_IP);
    assert_eq!(stats.pending_replies, 4);
    assert_eq!(stats.tcp_flow_count, 0);
    assert_eq!(stats.udp_flow_count, 0);
}

#[test]
fn guest_mac_learning_uses_first_frame_source_for_replies() {
    let mut backend = NatBackend::new();
    let first = EthernetFrame::build(BROADCAST_MAC, GUEST_MAC, 0x88b5, &[0xab]);
    backend.transmit(&first);
    assert_eq!(backend.guest_mac(), Some(GUEST_MAC));

    backend.transmit(&arp_request(OTHER_GUEST_MAC, GUEST_IP, GATEWAY_IP));
    let reply = backend.poll_receive().unwrap();
    let eth = EthernetFrame::parse(&reply).unwrap();
    assert_eq!(eth.dst, GUEST_MAC);
    assert_eq!(eth.src, GATEWAY_MAC);
}

#[test]
fn dns_and_internet_packets_leave_whole() {
    let mut backend = NatBackend::new();
    let dns = udp_guest_frame(DNS_IP, 53, 53000, b"dns-query");
    let server = [93, 184, 216, 34];
    let web = tcp_guest_frame(server, 80, 49152, 1, 0, TCP_FLAG_SYN, &[]);
    for frame in [dns, web] {
        backend.transmit(&frame);
        assert!(backend.poll_receive().is_none());
        assert_eq!(backend.poll_outbound_ipv4(), Some(frame[14..].to_vec()));
    }
}

#[test]
fn every_udp_reply_reaches_the_guest() {
    let Some(echo) = loopback_udp_socket() else {
        return;
    };
    let timeout = Some(std::time::Duration::from_secs(5));
    echo.set_read_timeout(timeout).unwrap();
    let port = echo.local_addr().unwrap().port();
    let mut backend = NatBackend::with_outbound_handler(
        HostSocketOutboundIpv4Handler::with_dns_resolver(StdIpv4Addr::LOCALHOST),
    );
    backend.transmit(&udp_guest_frame([127, 0, 0, 1], port, 49152, b"hello"));
    let mut buf = [0; 64];
    let (len, peer) = echo.recv_from(&mut buf).unwrap();
    assert_eq!(&buf[..len], b"hello");
    echo.send_to(b"one", peer).unwrap();
    echo.send_to(b"two", peer).unwrap();
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    while backend.pending_receive_len() < 2 && std::time::Instant::now() < deadline {
        backend.poll_host_sockets();
        std::thread::sleep(std::time::Duration::from_millis(1));
    }
    for payload in [b"one", b"two"] {
        let reply = backend.poll_receive().unwrap();
        let (eth, ip, udp) = parse_ipv4_udp_payload(&reply);
        assert_eq!((eth.dst, eth.src), (GUEST_MAC, GATEWAY_MAC));
        assert_eq!((ip.src, ip.dst), ([127, 0, 0, 1], GUEST_IP));
        assert_eq!((udp.src_port, udp.dst_port), (port, 49152));
        assert_eq!(udp.payload, payload);
        assert_eq!(udp_checksum(ip.src, ip.dst, udp.segment), 0);
    }
    let stats = backend.stats();
    assert_eq!(stats.udp_datagrams, 1);
    assert_eq!((stats.pending_replies, stats.udp_flow_count), (0, 1));
}

#[test]
fn host_socket_udp_flows_evict_after_idle_timeout() {
    let Some(echo) = loopback_udp_socket() else {
        return;
    };
    let port = echo.local_addr().unwrap().port();
    let handler = HostSocketOutboundIpv4Handler::with_dns_resolver(StdIpv4Addr::LOCALHOST)
        .with_idle_timeout_ms(200);
    let mut backend = NatBackend::with_outbound_handler(handler);

    // The timeout must exceed the time transmit itself takes: it stamps the flow, opens the socket
    // and then sweeps, so with 2 ms a slow runner evicted the flow before this first assertion.
    backend.transmit(&udp_guest_frame([127, 0, 0, 1], port, 49152, b"hello"));
    assert_eq!(backend.stats().udp_flow_count, 1);
    std::thread::sleep(std::time::Duration::from_millis(400));
    backend.poll_host_sockets();
    assert_eq!(backend.stats().udp_flow_count, 0);
}

/// A connected UDP flow whose sends fail is dropped, so the guest's next datagram gets a fresh
/// socket. After a network switch the old source address fails every send and a guest that keeps
/// sending never let the flow idle out; here a closed loopback port fails the next send instead.
#[test]
fn host_socket_udp_flow_whose_send_fails_gets_a_new_socket() {
    let Some(closed) = loopback_udp_socket() else {
        return;
    };
    let port = closed.local_addr().unwrap().port();
    drop(closed);
    let handler = HostSocketOutboundIpv4Handler::with_dns_resolver(StdIpv4Addr::LOCALHOST);
    let mut backend = NatBackend::with_outbound_handler(handler);

    backend.transmit(&udp_guest_frame([127, 0, 0, 1], port, 49160, b"one"));
    assert_eq!(backend.stats().udp_flow_count, 1);
    // The port-unreachable answer arrives on its own time; a later send then fails.
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    loop {
        backend.transmit(&udp_guest_frame([127, 0, 0, 1], port, 49160, b"again"));
        if backend.stats().udp_flow_count == 0 {
            break;
        }
        assert!(
            std::time::Instant::now() < deadline,
            "a flow whose sends fail is kept"
        );
        std::thread::sleep(std::time::Duration::from_millis(10));
    }
}

/// A VM pause is not idle time: a flow idle only across a pause longer than the
/// idle timeout survives it (vm_clock).
#[test]
fn host_socket_udp_flows_survive_a_vm_pause_longer_than_the_idle_timeout() {
    let Some(echo) = loopback_udp_socket() else {
        return;
    };
    let port = echo.local_addr().unwrap().port();
    let handler = HostSocketOutboundIpv4Handler::with_dns_resolver(StdIpv4Addr::LOCALHOST)
        .with_idle_timeout_ms(200);
    let mut backend = NatBackend::with_outbound_handler(handler);

    backend.transmit(&udp_guest_frame([127, 0, 0, 1], port, 49152, b"hello"));
    crate::vm_clock::pause();
    std::thread::sleep(std::time::Duration::from_millis(400));
    crate::vm_clock::resume();
    backend.poll_host_sockets();
    assert_eq!(backend.stats().udp_flow_count, 1);
}

/// Polling alone once refreshed every flow: idle ones never timed out, and a
/// full table evicted active transfers.
#[test]
fn polling_an_idle_tcp_flow_is_not_activity_but_host_data_is() {
    let (go, wait) = std::sync::mpsc::channel::<()>();
    let handler = HostSocketOutboundIpv4Handler::with_dns_resolver(StdIpv4Addr::LOCALHOST);
    let Some((mut nat, mut guest, server)) =
        connect_with(handler, 64 * 1024, None, move |mut stream| {
            wait.recv().unwrap();
            stream.write_all(b"pong").unwrap();
        })
    else {
        return;
    };
    let stamp = |nat: &HostNat| {
        let flow = nat.outbound_ipv4.tcp_flows.values().next().unwrap();
        flow.last_activity
    };
    // The handshake's own answers settle first.
    tick(&mut nat, &mut guest, MSS);
    let idle = stamp(&nat);
    std::thread::sleep(std::time::Duration::from_millis(5));
    for _ in 0..32 {
        tick(&mut nat, &mut guest, MSS);
    }
    assert_eq!(stamp(&nat), idle);
    go.send(()).unwrap();
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    while guest.data != b"pong" {
        assert!(std::time::Instant::now() < deadline, "no host payload");
        tick(&mut nat, &mut guest, MSS);
        std::thread::yield_now();
    }
    assert!(stamp(&nat) > idle);
    server.join().unwrap();
}
