#![cfg(unix)]

use std::net::{Ipv4Addr, TcpListener, TcpStream};
use std::time::Duration;

/// Reserve a port with an established four-tuple but no listening socket, so
/// a new SYN to it matches no PCB and is refused. A bound, unconnected Darwin
/// socket drops SYNs instead, and the connect ends in ETIMEDOUT, not RST.
pub(super) fn reserved_refusing_endpoint() -> (TcpStream, TcpStream) {
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
    let reserved =
        TcpStream::connect_timeout(&listener.local_addr().unwrap(), Duration::from_secs(2))
            .unwrap();
    let (peer, _) = listener.accept().unwrap();
    (reserved, peer)
}
