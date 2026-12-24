//! Host sockets std cannot open: a TCP connect that does not block, and
//! unprivileged ICMP.

use std::{
    io,
    net::{Ipv4Addr as StdIpv4Addr, TcpStream, UdpSocket},
    os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd},
};

pub(crate) fn would_block(err: &io::Error) -> bool {
    matches!(
        err.kind(),
        io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted
    )
}

pub(crate) fn tcp_connect_error(stream: &TcpStream) -> io::Result<Option<i32>> {
    match stream.take_error()? {
        Some(err) => Ok(Some(err.raw_os_error().unwrap_or(1))),
        None => {
            // A zero-length peek can succeed before the connection completes.
            // An established peer, not receipt of application data, proves readiness.
            match stream.peer_addr() {
                Ok(_) => Ok(Some(0)),
                Err(err) if would_block(&err) => Ok(None),
                Err(err) if err.kind() == io::ErrorKind::NotConnected => Ok(None),
                Err(err) => Ok(Some(err.raw_os_error().unwrap_or(1))),
            }
        }
    }
}

fn ipv4_socket(kind: libc::c_int, protocol: libc::c_int) -> io::Result<OwnedFd> {
    // SAFETY: socket takes integer constants; the result is checked below.
    let fd = unsafe { libc::socket(libc::AF_INET, kind, protocol) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: the new descriptor is transferred exactly once; F_SETFD takes an integer.
    unsafe {
        libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC);
        Ok(OwnedFd::from_raw_fd(fd))
    }
}

/// An unprivileged ICMP socket. It is a datagram socket, which is all that
/// `UdpSocket` needs of it.
pub(crate) fn icmp_socket() -> io::Result<UdpSocket> {
    let socket = UdpSocket::from(ipv4_socket(libc::SOCK_DGRAM, libc::IPPROTO_ICMP)?);
    socket.set_nonblocking(true)?;
    Ok(socket)
}

/// macOS refuses to send a datagram over 9216 bytes until the send buffer is
/// set larger. Best effort: smaller ones go either way.
pub(crate) fn allow_large_datagrams(fd: RawFd) {
    let bytes: libc::c_int = 65_535;
    // SAFETY: fd is a socket; bytes is a c_int that outlives the call.
    unsafe {
        libc::setsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_SNDBUF,
            (&raw const bytes).cast(),
            std::mem::size_of_val(&bytes) as libc::socklen_t,
        )
    };
}

/// The stream may still be connecting (`tcp_connect_error`): a connect that
/// blocks here would stall the NAT for the whole handshake timeout.
pub(crate) fn nonblocking_tcp_connect(dst: StdIpv4Addr, port: u16) -> io::Result<TcpStream> {
    let stream = TcpStream::from(ipv4_socket(libc::SOCK_STREAM, 0)?);
    stream.set_nonblocking(true)?;
    set_host_keepalive(stream.as_raw_fd());
    let address = sockaddr(dst, port);
    // SAFETY: address is an initialized IPv4 sockaddr of the length passed.
    let connected = unsafe {
        libc::connect(
            stream.as_raw_fd(),
            (&raw const address).cast(),
            std::mem::size_of_val(&address) as libc::socklen_t,
        )
    };
    if connected != 0 {
        let error = io::Error::last_os_error();
        if error.raw_os_error() != Some(libc::EINPROGRESS) {
            return Err(error);
        }
    }
    Ok(stream)
}

pub(crate) fn sockaddr(ip: StdIpv4Addr, port: u16) -> libc::sockaddr_in {
    // SAFETY: sockaddr_in consists of integer fields; zero is a valid initializer.
    let mut address: libc::sockaddr_in = unsafe { std::mem::zeroed() };
    #[cfg(target_os = "macos")]
    {
        address.sin_len = std::mem::size_of_val(&address) as u8;
    }
    address.sin_family = libc::AF_INET as libc::sa_family_t;
    address.sin_port = port.to_be();
    address.sin_addr.s_addr = u32::from_ne_bytes(ip.octets());
    address
}

/// The NAT answers Windows' own keepalive probes itself (host_socket.rs), so a connection whose
/// far end went away (the Mac changed networks, or slept and woke elsewhere) looked alive to
/// Windows for as long as it stayed idle: mail stopped arriving, an RDP or SSH session froze. With
/// the Mac's keepalive on, an idle connection that stops answering fails after about two minutes,
/// and the guest gets a reset (TcpResetReason::HostRead) and reconnects. Best effort.
#[cfg(target_os = "macos")]
pub(crate) fn set_host_keepalive(fd: RawFd) {
    for (level, name, value) in [
        (libc::SOL_SOCKET, libc::SO_KEEPALIVE, 1),
        (
            libc::IPPROTO_TCP,
            libc::TCP_KEEPALIVE,
            HOST_KEEPALIVE_IDLE_S,
        ),
        (
            libc::IPPROTO_TCP,
            libc::TCP_KEEPINTVL,
            HOST_KEEPALIVE_INTERVAL_S,
        ),
        (libc::IPPROTO_TCP, libc::TCP_KEEPCNT, HOST_KEEPALIVE_PROBES),
    ] {
        let value: libc::c_int = value;
        // SAFETY: fd is a TCP socket; value is a c_int that outlives the call.
        unsafe {
            libc::setsockopt(
                fd,
                level,
                name,
                (&value as *const libc::c_int).cast(),
                std::mem::size_of::<libc::c_int>() as libc::socklen_t,
            )
        };
    }
}

#[cfg(not(target_os = "macos"))]
pub(crate) fn set_host_keepalive(_fd: RawFd) {}

pub(crate) const HOST_KEEPALIVE_IDLE_S: i32 = 60;
pub(crate) const HOST_KEEPALIVE_INTERVAL_S: i32 = 10;
pub(crate) const HOST_KEEPALIVE_PROBES: i32 = 6;
