use super::super::super::sockaddr;
use std::net::{Ipv4Addr, TcpStream};
use std::os::fd::{AsRawFd, FromRawFd};

/// A bound socket that does not listen.
pub(in crate::net_nat::tests) fn reserved_nonlistening_socket() -> TcpStream {
    // SAFETY: socket takes integer constants; bind below fails on a bad one.
    let fd = unsafe { libc::socket(libc::AF_INET, libc::SOCK_STREAM, 0) };
    assert!(fd >= 0);
    // SAFETY: the new descriptor is transferred exactly once.
    let stream = unsafe { TcpStream::from_raw_fd(fd) };
    let address = sockaddr(Ipv4Addr::LOCALHOST, 0);
    // SAFETY: address is initialized and its exact length is passed to bind.
    let result = unsafe {
        libc::bind(
            stream.as_raw_fd(),
            (&raw const address).cast(),
            std::mem::size_of_val(&address) as _,
        )
    };
    assert_eq!(result, 0, "bind: {}", std::io::Error::last_os_error());
    stream
}
