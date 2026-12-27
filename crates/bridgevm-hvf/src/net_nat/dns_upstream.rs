//! Where guest queries for 10.0.2.3 go: the host's nameservers from resolv.conf.
//!
//! macOS rewrites /etc/resolv.conf when the network changes (Wi-Fi switch, VPN
//! toggle, wake on another network), so the file is checked again at most once
//! a second while queries arrive, and parsed again only when its inode, size or
//! mtime changed. A UDP flow is keyed by the server it was opened to, so new
//! queries go to the new server and old flows simply idle out.
//!
//! The guest knows only 10.0.2.3, so it can't try the Mac's other nameservers
//! itself: when the one in use stops replying, its queries go to the next.

use std::{
    ffi::CString,
    io::Read,
    net::{IpAddr, Ipv4Addr, SocketAddr, SocketAddrV6},
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
    time::SystemTime,
};

pub(crate) const MAX_RESOLV_CONF_BYTES: u64 = 64 * 1024;
/// Only when resolv.conf names no usable nameserver at all (or is missing).
pub(crate) const FALLBACK_DNS_SERVER: SocketAddr =
    SocketAddr::new(IpAddr::V4(Ipv4Addr::new(1, 1, 1, 1)), 53);
pub(crate) const RESOLV_CONF_RECHECK_MS: u64 = 1_000;

type FileStamp = (u64, u64, Option<SystemTime>);

/// A server is given up after two unanswered queries, the first this old and the second
/// old enough to have been answered too.
pub(crate) const DNS_SILENCE_MS: u64 = 1_500;
const DNS_ANSWER_MS: u64 = 500;
/// Queries lost longer ago than this say nothing about the server now.
const DNS_SILENCE_STALE_MS: u64 = 10_000;
/// How long guest DNS stays off the first server before trying it again.
pub(crate) const DNS_FIRST_AGAIN_MS: u64 = 60_000;

/// Queries sent since the current server last replied.
#[derive(Debug)]
struct Unanswered {
    first_ms: u64,
    second_ms: Option<u64>,
    last_ms: u64,
}

#[derive(Debug)]
pub(crate) struct DnsUpstream {
    /// None keeps `servers` fixed.
    resolv_conf: Option<PathBuf>,
    stamp: Option<FileStamp>,
    pub(crate) next_check_ms: u64,
    /// What the Mac lists, in the order to use them; never empty.
    pub(crate) servers: Vec<SocketAddr>,
    /// The one of `servers` in use.
    current: usize,
    pub(crate) server: SocketAddr,
    unanswered: Option<Unanswered>,
    first_again_ms: Option<u64>,
    /// Changes of the Mac's first server since the first read. Moving to another listed server
    /// is not one: each change makes Windows flush its DNS cache.
    pub(crate) changes: u64,
}

impl DnsUpstream {
    pub(crate) fn fixed(server: IpAddr) -> Self {
        Self::new(vec![SocketAddr::new(server, 53)])
    }

    pub(crate) fn from_resolv_conf(path: PathBuf) -> Self {
        let servers = servers_or_fallback(&path);
        Self {
            stamp: file_stamp(&path),
            resolv_conf: Some(path),
            next_check_ms: RESOLV_CONF_RECHECK_MS,
            ..Self::new(servers)
        }
    }

    fn new(servers: Vec<SocketAddr>) -> Self {
        Self {
            resolv_conf: None,
            stamp: None,
            next_check_ms: u64::MAX,
            server: servers[0],
            servers,
            current: 0,
            unanswered: None,
            first_again_ms: None,
            changes: 0,
        }
    }

    /// The server in use at `now_ms` on the handler's clock.
    pub(crate) fn server_at(&mut self, now_ms: u64) -> SocketAddr {
        if now_ms < self.next_check_ms {
            return self.server;
        }
        self.next_check_ms = now_ms.saturating_add(RESOLV_CONF_RECHECK_MS);
        if let Some(path) = &self.resolv_conf {
            let stamp = file_stamp(path);
            if stamp != self.stamp {
                self.stamp = stamp;
                let servers = servers_or_fallback(path);
                if servers[0] != self.servers[0] {
                    self.changes = self.changes.saturating_add(1);
                }
                self.servers = servers;
                self.use_server(0);
            }
        }
        if self.first_again_ms.is_some_and(|due| now_ms >= due) {
            self.use_server(0);
        }
        self.server
    }

    /// The server for a guest query sent at `now_ms`: the next one listed once the current one
    /// has left two queries without any reply.
    pub(crate) fn server_for_query(&mut self, now_ms: u64) -> SocketAddr {
        self.server_at(now_ms);
        let age = |sent_ms| now_ms.saturating_sub(sent_ms);
        match &mut self.unanswered {
            Some(queries) if age(queries.last_ms) <= DNS_SILENCE_STALE_MS => {
                let silent = age(queries.first_ms) >= DNS_SILENCE_MS
                    && queries.second_ms.is_some_and(|ms| age(ms) >= DNS_ANSWER_MS);
                if !silent || self.servers.len() == 1 {
                    queries.second_ms.get_or_insert(now_ms);
                    queries.last_ms = now_ms;
                    return self.server;
                }
                self.first_again_ms
                    .get_or_insert(now_ms.saturating_add(DNS_FIRST_AGAIN_MS));
                self.use_server((self.current + 1) % self.servers.len());
            }
            _ => {}
        }
        self.unanswered = Some(Unanswered {
            first_ms: now_ms,
            second_ms: None,
            last_ms: now_ms,
        });
        self.server
    }

    /// `server` sent a reply. Any reply counts, an error answer too.
    pub(crate) fn replied(&mut self, server: SocketAddr) {
        if server == self.server {
            self.unanswered = None;
        }
    }

    /// No other listed server is left to try after the one in use.
    pub(crate) fn on_last_server(&self) -> bool {
        self.current + 1 == self.servers.len()
    }

    fn use_server(&mut self, index: usize) {
        self.current = index;
        self.server = self.servers[index];
        self.unanswered = None;
        if index == 0 {
            self.first_again_ms = None;
        }
    }
}

fn servers_or_fallback(path: &Path) -> Vec<SocketAddr> {
    let servers = nameservers_from_path(path);
    if servers.is_empty() {
        return vec![FALLBACK_DNS_SERVER];
    }
    servers
}

fn file_stamp(path: &Path) -> Option<FileStamp> {
    let meta = std::fs::metadata(path).ok()?;
    Some((meta.ino(), meta.len(), meta.modified().ok()))
}

/// The nameservers listed, IPv4 before IPv6. The file is host input, so it is
/// read with a size cap.
pub(crate) fn nameservers_from_path(path: &Path) -> Vec<SocketAddr> {
    let mut servers = Vec::new();
    for line in read_capped(path).unwrap_or_default().lines() {
        let mut words = line.split_whitespace();
        if words.next() != Some("nameserver") {
            continue;
        }
        if let Some(server) = words.next().and_then(parse_nameserver) {
            if !servers.contains(&server) {
                servers.push(server);
            }
        }
    }
    servers.sort_by_key(SocketAddr::is_ipv6); // stable: the Mac's order otherwise
    servers
}

fn read_capped(path: &Path) -> Option<String> {
    let file = std::fs::File::open(path).ok()?;
    if file.metadata().ok()?.len() > MAX_RESOLV_CONF_BYTES {
        return None;
    }
    let mut bytes = Vec::new();
    file.take(MAX_RESOLV_CONF_BYTES + 1)
        .read_to_end(&mut bytes)
        .ok()?;
    if bytes.len() as u64 > MAX_RESOLV_CONF_BYTES {
        return None;
    }
    String::from_utf8(bytes).ok()
}

/// `addr` or, for IPv6, `addr%zone`: macOS lists a link-local nameserver
/// with its interface (`fe80::1%en0`), which the socket needs as scope id.
pub(crate) fn parse_nameserver(word: &str) -> Option<SocketAddr> {
    let (addr, zone) = match word.split_once('%') {
        Some((addr, zone)) => (addr, Some(zone)),
        None => (word, None),
    };
    match addr.parse::<IpAddr>().ok()? {
        IpAddr::V4(ip) => Some(SocketAddr::new(ip.into(), 53)),
        IpAddr::V6(ip) => {
            let scope_id = match zone {
                None => 0,
                Some(zone) => zone.parse().ok().or_else(|| interface_index(zone))?,
            };
            Some(SocketAddrV6::new(ip, 53, 0, scope_id).into())
        }
    }
}

fn interface_index(name: &str) -> Option<u32> {
    let name = CString::new(name).ok()?;
    // SAFETY: `name` is a valid NUL-terminated string for the whole call.
    let index = unsafe { libc::if_nametoindex(name.as_ptr()) };
    (index != 0).then_some(index)
}
