//! Inbound port forwards: a connection to a host port becomes a TCP
//! connection from the gateway to a guest port, then proxied like the
//! guest's own connections. Listeners bind 127.0.0.1 only, so nothing on
//! the network reaches the guest through them.

use super::*;

use std::collections::VecDeque;
use std::net::{Ipv4Addr as StdIpv4Addr, TcpListener, TcpStream};
use std::os::fd::AsRawFd;

/// Host 127.0.0.1:`host` to the guest's TCP port `guest`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PortForward {
    pub host: u16,
    pub guest: u16,
}

#[derive(Debug)]
pub(crate) struct ForwardListener {
    pub(crate) listener: TcpListener,
    /// The Mac port asked for (0 in tests: any free port).
    pub(crate) host_port: u16,
    pub(crate) guest_port: u16,
    pub(crate) readable: bool,
    pub(crate) watched: bool,
    /// forward-unanswered was printed and no connection opened since.
    pub(crate) unanswered: bool,
}

/// The gateway ports forwarded connections come from, as the guest sees them.
const FORWARD_SOURCE_PORTS: std::ops::RangeInclusive<u16> = 40_000..=49_151;

/// `BRIDGEVM_NET_FORWARD`: comma-separated `HOST:GUEST` TCP port pairs.
pub fn forwards_from_env() -> Vec<PortForward> {
    std::env::var("BRIDGEVM_NET_FORWARD")
        .map(|spec| parse_forwards(&spec))
        .unwrap_or_default()
}

/// The forwards the app set while Windows runs (`BVNETFORWARD`, agent_console), for the NAT's next
/// poll. A probe runs one VM; tests, each on its own thread, keep their own.
#[cfg(not(test))]
fn requested<R>(f: impl FnOnce(&mut Option<Vec<PortForward>>) -> R) -> R {
    static REQUESTED: std::sync::Mutex<Option<Vec<PortForward>>> = std::sync::Mutex::new(None);
    f(&mut REQUESTED
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner))
}

#[cfg(test)]
fn requested<R>(f: impl FnOnce(&mut Option<Vec<PortForward>>) -> R) -> R {
    thread_local! {
        static REQUESTED: std::cell::RefCell<Option<Vec<PortForward>>> = const { std::cell::RefCell::new(None) };
    }
    REQUESTED.with(|requested| f(&mut requested.borrow_mut()))
}

/// Ask the NAT to forward exactly `forwards`, and kick it so it does so without waiting for traffic.
pub fn request_forwards(forwards: Vec<PortForward>) {
    requested(|requested| *requested = Some(forwards));
    if let Some(kick) = NET_RX_HOOK.get() {
        kick();
    }
}

/// The forwards asked for since the last call, for the NAT's poll.
pub fn take_requested_forwards() -> Option<Vec<PortForward>> {
    requested(Option::take)
}

/// An entry that does not parse is left out, said once in the log.
pub fn parse_forwards(spec: &str) -> Vec<PortForward> {
    let entries = spec
        .split(',')
        .map(str::trim)
        .filter(|entry| !entry.is_empty());
    entries
        .filter_map(|entry| {
            let forward = entry.split_once(':').and_then(|(host, guest)| {
                Some(PortForward {
                    host: host.trim().parse().ok()?,
                    guest: guest.trim().parse().ok().filter(|&port| port != 0)?,
                })
            });
            if forward.is_none() {
                eprintln!("virtio-net NAT port forward '{entry}' is off: write it as HOST:GUEST");
            }
            forward
        })
        .collect()
}

/// The line the app turns into its notice (HvfPortForwardNotice.swift): the
/// Mac port could not be opened, usually because another app holds it.
pub(crate) fn forward_off_line(forward: &PortForward) -> String {
    format!(
        "BVNET forward-off host={} guest={}",
        forward.host, forward.guest
    )
}

/// The lines the app turns into its notice (HvfPortForwardNotice.swift): Windows refused, or never
/// answered, a forwarded connection on `guest`, so the Mac client got only a closed connection; and
/// a later one opened.
pub(crate) fn forward_unanswered_line(guest: u16) -> String {
    format!("BVNET forward-unanswered guest={guest}")
}

pub(crate) fn forward_answered_line(guest: u16) -> String {
    format!("BVNET forward-answered guest={guest}")
}

impl HostSocketOutboundIpv4Handler {
    /// A forwarded connection to `guest_port` opened (`answered`) or was refused or given up:
    /// said once each way, so the notice shows while connections fail and goes when one works.
    pub(crate) fn note_forward_answer(&mut self, guest_port: u16, answered: bool) {
        for forward in self
            .forwards
            .iter_mut()
            .filter(|f| f.guest_port == guest_port)
        {
            if forward.unanswered == answered {
                forward.unanswered = !answered;
                crate::host_log::out(if answered {
                    forward_answered_line(guest_port)
                } else {
                    forward_unanswered_line(guest_port)
                });
            }
        }
    }

    /// Listens on 127.0.0.1 for each forward. A port another app holds turns
    /// that forward off, said once in the log; the others and the VM go on.
    pub fn with_forwards(mut self, forwards: &[PortForward]) -> Self {
        for forward in forwards {
            self.open_forward(forward);
        }
        self
    }

    /// The forwards the app set while Windows runs. A rule kept keeps its listener and its connections, a
    /// rule gone closes its listener, and a new rule, or one that was off, is opened.
    pub(crate) fn set_forwards(&mut self, forwards: &[PortForward]) {
        let same = |open: &ForwardListener, forward: &PortForward| {
            open.host_port == forward.host && open.guest_port == forward.guest
        };
        // A Mac port moved to another Windows port keeps its listener. Closing it and binding the
        // port again failed (EADDRINUSE) while a connection that had just used it was closing, and
        // the rule went off.
        for open in &mut self.forwards {
            if forwards.iter().any(|forward| same(open, forward)) {
                continue;
            }
            if let Some(moved) = forwards
                .iter()
                .find(|forward| forward.host == open.host_port)
            {
                println!(
                    "virtio-net NAT port forward 127.0.0.1:{} -> guest port {} (was {})",
                    open.host_port, moved.guest, open.guest_port
                );
                open.guest_port = moved.guest;
            }
        }
        self.forwards.retain_mut(|open| {
            let kept = forwards.iter().any(|forward| same(open, forward));
            // The app clears its notices at each change: a kept rule's next refusal is said again.
            open.unanswered = false;
            if !kept {
                println!(
                    "virtio-net NAT port forward 127.0.0.1:{} -> guest port {} closed",
                    open.host_port, open.guest_port
                );
            }
            kept
        });
        for forward in forwards {
            if !self.forwards.iter().any(|open| same(open, forward)) {
                self.open_forward(forward);
            }
        }
    }

    fn open_forward(&mut self, forward: &PortForward) {
        let bound = TcpListener::bind((StdIpv4Addr::LOCALHOST, forward.host))
            .and_then(|listener| listener.set_nonblocking(true).map(|()| listener));
        match bound {
            Ok(listener) => {
                println!(
                    "virtio-net NAT port forward 127.0.0.1:{} -> guest port {}",
                    forward.host, forward.guest
                );
                self.forwards.push(ForwardListener {
                    listener,
                    host_port: forward.host,
                    guest_port: forward.guest,
                    readable: true,
                    watched: false,
                    unanswered: false,
                });
            }
            Err(error) => {
                crate::host_log::out(forward_off_line(forward));
                eprintln!(
                    "virtio-net NAT port forward 127.0.0.1:{} -> guest port {} is off: {error}",
                    forward.host, forward.guest
                );
            }
        }
    }

    #[cfg(test)]
    pub(crate) fn forward_host_ports(&self) -> Vec<u16> {
        let ports = self
            .forwards
            .iter()
            .map(|f| f.listener.local_addr().unwrap().port());
        ports.collect()
    }

    /// Each connection waiting on a forward becomes a flow that opens the
    /// guest port with a SYN from the gateway.
    pub(crate) fn accept_forwarded(
        &mut self,
        guest_mac: MacAddr,
        reply_queue: &mut VecDeque<Vec<u8>>,
        stats: &mut NatStats,
    ) {
        for index in 0..self.forwards.len() {
            let forward = &mut self.forwards[index];
            if !forward.watched {
                // Registered on first use, like flows: the wake thread may
                // start only once the VMM has set its hook.
                forward.watched = watch_socket(&self.wake, forward.listener.as_raw_fd(), false);
            } else if !forward.readable {
                continue;
            }
            let guest_port = forward.guest_port;
            loop {
                match self.forwards[index].listener.accept() {
                    Ok((stream, _)) => {
                        self.open_forwarded(stream, guest_port, guest_mac, reply_queue, stats)
                    }
                    Err(error) => {
                        let forward = &mut self.forwards[index];
                        if would_block(&error) {
                            forward.readable = !forward.watched;
                        }
                        break;
                    }
                }
            }
        }
    }

    fn open_forwarded(
        &mut self,
        stream: TcpStream,
        guest_port: u16,
        guest_mac: MacAddr,
        reply_queue: &mut VecDeque<Vec<u8>>,
        stats: &mut NatStats,
    ) {
        if stream.set_nonblocking(true).is_err() {
            return;
        }
        set_host_keepalive(stream.as_raw_fd());
        let Some(source_port) = self.free_forward_source_port(guest_port) else {
            return;
        };
        let key = TcpFlowKey {
            guest_ip: GUEST_IP,
            guest_port,
            dst_ip: GATEWAY_IP,
            dst_port: source_port,
        };
        let now = self.now_ms();
        let our_seq = self.next_tcp_isn();
        let fd = stream.as_raw_fd();
        // The guest's window is unknown until its SYN-ACK: nothing is sent before.
        let mut flow = TcpFlow::new(stream, 0, our_seq, 0, None, now);
        flow.state = TcpProxyState::Opening;
        flow.watched = watch_socket(&self.wake, fd, false);
        flow.syn_sent(now);
        flow.queue_syn(&key, guest_mac, reply_queue);
        stats.tcp_segments_out = stats.tcp_segments_out.saturating_add(1);
        self.tcp_flows.insert(key, flow);
        self.evict_idle_flows();
    }

    fn free_forward_source_port(&mut self, guest_port: u16) -> Option<u16> {
        let (first, last) = (*FORWARD_SOURCE_PORTS.start(), *FORWARD_SOURCE_PORTS.end());
        let span = last - first + 1;
        (0..span).find_map(|_| {
            let port = first + self.forward_source_cursor % span;
            self.forward_source_cursor = self.forward_source_cursor.wrapping_add(1);
            let key = TcpFlowKey {
                guest_ip: GUEST_IP,
                guest_port,
                dst_ip: GATEWAY_IP,
                dst_port: port,
            };
            (!self.tcp_flows.contains_key(&key)).then_some(port)
        })
    }
}
