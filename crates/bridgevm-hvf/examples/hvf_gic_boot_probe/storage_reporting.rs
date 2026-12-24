//! NVMe persistence and the run's media and network records.

use crate::*;

pub(crate) fn write_named_bytes(path: &str, bytes: &[u8], label: &str) {
    std::fs::write(path, bytes).unwrap_or_else(|e| panic!("{label} to {path}: {e}"));
    println!("{label}: {path} ({} bytes)", bytes.len());
}

pub(crate) fn print_media_writes(subject: &str, writes: &[MediaWrite]) {
    for write in writes {
        println!(
            "{}: {} ({} bytes)",
            write.kind.label(subject),
            write.path.display(),
            write.bytes
        );
    }
}

#[path = "storage_persistence.rs"]
mod persistence;
pub(crate) use persistence::*;

pub(crate) fn print_net_nat_stats(stats: NatStats) {
    println!(
        "virtio-net NAT stats: guest_frames={} arp_requests={} dhcp_discover={} dhcp_request={} dns_queries={} icmp_echo={} tcp_segments={} udp_datagrams={} other={} pending_replies={} lease={}.{}.{}.{} tcp_flows={} udp_flows={} rst_hostread={} rst_connect={} tcp_noflow_drops={}",
        stats.guest_frames,
        stats.arp_requests,
        stats.dhcp_discover,
        stats.dhcp_request,
        stats.dns_queries,
        stats.icmp_echo,
        stats.tcp_segments,
        stats.udp_datagrams,
        stats.other,
        stats.pending_replies,
        stats.dhcp_lease_ip[0],
        stats.dhcp_lease_ip[1],
        stats.dhcp_lease_ip[2],
        stats.dhcp_lease_ip[3],
        stats.tcp_flow_count,
        stats.udp_flow_count,
        stats.rst_hostread,
        stats.rst_connect,
        stats.tcp_noflow_drops,
    );
    println!(
        "virtio-net NAT drops/again: malformed={} oversize={} ipv4_fragments={} unsupported_ipv6={} no_guest_mac={} udp_recv_again={} tcp_connect_again={} tcp_read_again={} tcp_write_again={} socket_errors={}",
        stats.dropped_malformed_frames, stats.dropped_oversize_frames,
        stats.dropped_ipv4_fragments, stats.dropped_unsupported_ipv6, stats.dropped_no_guest_mac,
        stats.udp_recv_again,
        stats.tcp_connect_again,
        stats.tcp_read_again,
        stats.tcp_write_again,
        stats.socket_errors,
    );
}
