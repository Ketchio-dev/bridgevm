#![cfg(unix)]

use std::os::fd::AsRawFd;

/// Windows' keepalives are answered by the NAT, so only the Mac's own can notice a connection
/// whose far end went away while it was idle (a network change, sleep): it must be on.
#[cfg(target_os = "macos")]
#[test]
fn outbound_connections_use_the_macs_tcp_keepalive() {
    use super::super::{
        nonblocking_tcp_connect, HOST_KEEPALIVE_IDLE_S, HOST_KEEPALIVE_INTERVAL_S,
        HOST_KEEPALIVE_PROBES,
    };
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let stream = nonblocking_tcp_connect(std::net::Ipv4Addr::LOCALHOST, port).unwrap();
    let option = |level, name| {
        let mut value: libc::c_int = -1;
        let mut len = std::mem::size_of::<libc::c_int>() as libc::socklen_t;
        // SAFETY: value and len are valid for the call; the fd is the stream's live socket.
        let rc = unsafe {
            libc::getsockopt(
                stream.as_raw_fd(),
                level,
                name,
                (&mut value as *mut libc::c_int).cast(),
                &mut len,
            )
        };
        assert_eq!(rc, 0, "getsockopt: {}", std::io::Error::last_os_error());
        value
    };
    assert_ne!(option(libc::SOL_SOCKET, libc::SO_KEEPALIVE), 0);
    assert_eq!(
        option(libc::IPPROTO_TCP, libc::TCP_KEEPALIVE),
        HOST_KEEPALIVE_IDLE_S
    );
    assert_eq!(
        option(libc::IPPROTO_TCP, libc::TCP_KEEPINTVL),
        HOST_KEEPALIVE_INTERVAL_S
    );
    assert_eq!(
        option(libc::IPPROTO_TCP, libc::TCP_KEEPCNT),
        HOST_KEEPALIVE_PROBES
    );
}

/// A child of the VMM that kept a connection would hold it open after Windows closed it.
#[test]
fn a_child_process_does_not_inherit_guest_connections() {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let stream =
        super::super::nonblocking_tcp_connect(std::net::Ipv4Addr::LOCALHOST, port).unwrap();
    // SAFETY: F_GETFD takes no argument; the stream owns the descriptor.
    let flags = unsafe { libc::fcntl(stream.as_raw_fd(), libc::F_GETFD) };
    assert_ne!(flags & libc::FD_CLOEXEC, 0);
}

/// The std socket type on an ICMP descriptor sends and receives real pings.
#[cfg(target_os = "macos")]
#[test]
fn an_icmp_socket_pings_loopback() {
    let socket = super::super::icmp_socket().unwrap();
    let mut echo = [8, 0, 0, 0, 0x12, 0x34, 0, 1];
    let checksum = super::super::internet_checksum(&echo);
    echo[2..4].copy_from_slice(&checksum.to_be_bytes());
    match socket.send_to(&echo, ("127.0.0.1", 0)) {
        Err(e) if e.kind() == std::io::ErrorKind::PermissionDenied => return,
        sent => assert_eq!(sent.unwrap(), echo.len()),
    }
    let mut buf = [0; 128];
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    let len = loop {
        match socket.recv(&mut buf) {
            Ok(len) => break len,
            Err(e) => assert!(super::super::would_block(&e), "{e}"),
        }
        assert!(std::time::Instant::now() < deadline, "no reply");
        std::thread::sleep(std::time::Duration::from_millis(1));
    };
    let at = super::super::icmp_reply_payload_offset(&buf[..len]).unwrap();
    assert_eq!(buf[at + 6..at + 8], [0, 1]);
}
