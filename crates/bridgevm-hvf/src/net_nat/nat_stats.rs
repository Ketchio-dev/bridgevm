//! Typed userspace-NAT counters, including fail-closed ingress decisions.

use super::Ipv4Addr;

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct NatStats {
    pub guest_frames: u64,
    pub arp_requests: u64,
    pub dhcp_discover: u64,
    pub dhcp_request: u64,
    pub dns_queries: u64,
    pub icmp_echo: u64,
    pub tcp_segments: u64,
    pub udp_datagrams: u64,
    pub other: u64,
    pub arp_replies: u64,
    pub dhcp_offers: u64,
    pub dhcp_acks: u64,
    pub dns_replies: u64,
    pub icmp_replies: u64,
    pub icmp_forwarded: u64,
    pub icmp_external_replies: u64,
    pub tcp_segments_out: u64,
    pub udp_datagrams_out: u64,
    pub dhcp_lease_ip: Ipv4Addr,
    pub tcp_flow_count: usize,
    pub udp_flow_count: usize,
    pub pending_replies: usize,
    pub dropped_malformed_frames: u64,
    pub dropped_oversize_frames: u64,
    pub dropped_ipv4_fragments: u64,
    pub dropped_unsupported_ipv6: u64,
    pub dropped_no_guest_mac: u64,
    pub udp_recv_again: u64,
    pub tcp_connect_again: u64,
    pub tcp_read_again: u64,
    pub tcp_write_again: u64,
    pub socket_errors: u64,
    /// Host-to-guest segments resent after duplicate or partial guest ACKs.
    pub tcp_fast_retransmits: u64,
    /// Host-to-guest segments resent after a retransmission timeout.
    pub tcp_timeout_retransmits: u64,
    pub tcp_zero_window_probes: u64,
    /// Polls where a flow's host data waited for room in the guest's window.
    pub tcp_window_full: u64,
    /// Socket sweeps skipped while a full RX ring of frames waited.
    pub sweeps_deferred: u64,
    /// Times guest DNS moved to another host nameserver (resolv.conf changed).
    pub dns_server_changes: u64,
    /// Resets sent to the guest because the host connect for its SYN failed.
    pub rst_connect: u64,
    /// Resets sent to the guest because reading an established flow's host
    /// socket failed.
    pub rst_hostread: u64,
    /// Resets sent to the guest because writing its data to an established
    /// flow's host socket failed (the host peer reset or closed).
    pub rst_hostwrite: u64,
    /// Resets sent to the guest because the NAT dropped the flow: idle past
    /// its limit, or the oldest when the flow table was full.
    pub rst_evicted: u64,
    /// Guest TCP segments that matched no flow, dropped without a reset.
    pub tcp_noflow_drops: u64,
}
