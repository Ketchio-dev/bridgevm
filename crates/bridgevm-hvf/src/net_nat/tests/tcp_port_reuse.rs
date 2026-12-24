//! A guest that forgot a connection (a reboot) and opens a new one from the
//! same port to the same server.

#![cfg(unix)]

use super::fake_guest::*;
use super::helpers::loopback_tcp_listener;
use crate::net_nat::HostSocketOutboundIpv4Handler;
use crate::virtio_net::NetBackend;
use std::net::Ipv4Addr as StdIpv4Addr;
use std::time::{Duration, Instant};

#[test]
fn a_new_syn_replaces_the_connection_a_rebooted_guest_forgot() {
    let Some(listener) = loopback_tcp_listener() else {
        return;
    };
    let port = listener.local_addr().unwrap().port();
    let handler = HostSocketOutboundIpv4Handler::with_dns_resolver(StdIpv4Addr::LOCALHOST);
    let mut nat: HostNat = crate::net_nat::NatBackend::with_outbound_handler(handler);
    let mut servers = Vec::new();
    for boot in 0..2 {
        let mut guest = FakeGuest::new(port, 64 * 1024, Some(7));
        guest.seq += boot * 1_000_000;
        guest.acked = guest.seq + 1;
        nat.transmit(&guest.syn());
        let deadline = Instant::now() + Duration::from_secs(2);
        let ack = loop {
            nat.poll_host_sockets();
            if let Some(frame) = nat.poll_receive() {
                break guest.receive(&frame).expect("handshake ACK");
            }
            assert!(
                Instant::now() < deadline,
                "boot {boot}: the SYN got no answer"
            );
            std::thread::sleep(Duration::from_millis(1));
        };
        nat.transmit(&ack);
        servers.push(listener.accept().unwrap().0);
        assert_eq!(nat.stats().tcp_flow_count, 1);
    }
}
