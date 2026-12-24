//! KD (kernel-debug) serial bridge: PL011 <-> host Unix-domain socket.
//!
//! Both remaining bring-up frontiers — the HDA codec (why hdaudio.sys aborts
//! its function-group start before reading SUBORDINATE_NODE_COUNT) and the
//! venus/viogpu3d WDDM driver (why it fails post-start) — are blocked on the
//! same missing tool: guest-kernel visibility. Windows kernel debugging
//! (KDCOM over serial) provides it. Our PL011 already models the register
//! surface KDCOM needs: writes to UARTDR are captured (guest TX) and UARTDR
//! reads consume queued bytes (guest RX), with UARTFR reporting non-blocking
//! idle FIFOs. This bridge connects that serial to a host socket so a WinDbg
//! instance (running on another machine or a VZ Windows VM) can attach.
//!
//! The debuggee side is this transport; the debugger side (WinDbg + Windows
//! configured with `bcdedit /debug on` + `/dbgsettings serial`) is external.
//! Enable with `BRIDGEVM_KD_SERIAL_SOCKET=<path>`: the probe binds a Unix
//! listener there, accepts one non-blocking connection, and on each drain
//! forwards guest-TX bytes to the socket and socket bytes to guest-RX.

use std::io::{ErrorKind, Read, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};

use bridgevm_hvf::platform_virt::VirtPlatform;

// 1 MiB leaves ample room for a burst of KD packets, without letting an
// attached debugger that stops reading retain unlimited untrusted guest TX.
const MAX_PENDING_TX: usize = 1024 * 1024;

fn pump_tx(
    pending: &mut Vec<u8>,
    guest_tx: &[u8],
    peer: Option<&mut impl Write>,
    report: impl FnOnce(&str),
) -> bool {
    let Some(peer) = peer else {
        pending.clear();
        return false;
    };
    if guest_tx.len() >= MAX_PENDING_TX.saturating_sub(pending.len()) {
        pending.clear();
        report("kd-serial: debugger disconnected: 1 MiB transmit backlog limit reached");
        return false;
    }
    // Avoid Vec's geometric growth reserving more than the fixed ceiling.
    pending.reserve_exact(guest_tx.len());
    pending.extend_from_slice(guest_tx);
    if flush_pending(pending, peer).is_err() {
        pending.clear();
        report("kd-serial: debugger disconnected");
        return false;
    }
    true
}

fn flush_pending(pending: &mut Vec<u8>, writer: &mut impl Write) -> std::io::Result<()> {
    let mut sent = 0;
    let result = loop {
        if sent == pending.len() {
            break Ok(());
        }
        match writer.write(&pending[sent..]) {
            Ok(0) => break Err(ErrorKind::WriteZero.into()),
            Ok(n) => sent += n,
            Err(error) if error.kind() == ErrorKind::WouldBlock => break Ok(()),
            Err(error) if error.kind() == ErrorKind::Interrupted => continue,
            Err(error) => break Err(error),
        }
    };
    pending.drain(..sent);
    result
}

/// Live bridge over a Unix-domain socket. `None` (bridge disabled) unless
/// `BRIDGEVM_KD_SERIAL_SOCKET` is set.
pub struct KdSerialBridge {
    listener: UnixListener,
    path: PathBuf,
    peer: Option<UnixStream>,
    recv_scratch: [u8; 4096],
    pending_tx: Vec<u8>,
}

impl KdSerialBridge {
    /// Bind the listener from the env config, or return `None` when KD serial
    /// bridging is not requested.
    pub fn from_env() -> Option<Self> {
        let path = std::env::var_os("BRIDGEVM_KD_SERIAL_SOCKET")
            .filter(|value| !value.is_empty())
            .map(PathBuf::from)?;
        match Self::bind(&path) {
            Ok(bridge) => {
                eprintln!("kd-serial: listening on {}", path.display());
                Some(bridge)
            }
            Err(error) => {
                eprintln!("kd-serial: failed to bind {}: {error}", path.display());
                None
            }
        }
    }

    fn bind(path: &Path) -> std::io::Result<Self> {
        // A stale socket file from a previous run would make bind fail with
        // EADDRINUSE; the debuggee owns this path for the run's lifetime.
        let _ = std::fs::remove_file(path);
        let listener = UnixListener::bind(path)?;
        listener.set_nonblocking(true)?;
        Ok(Self {
            listener,
            path: path.to_path_buf(),
            peer: None,
            recv_scratch: [0u8; 4096],
            pending_tx: Vec::new(),
        })
    }

    /// Move one tick of bytes in both directions. Non-blocking throughout: a
    /// missing/half-open debugger never stalls the vCPU drain that calls this.
    pub fn pump(&mut self, platform: &mut VirtPlatform) {
        self.accept_if_needed();
        let Some(mut peer) = self.peer.take() else {
            // No debugger yet: still drain guest TX so the UART buffer cannot
            // grow without bound while waiting for an attach.
            let _ = platform.take_uart_output();
            self.pending_tx.clear();
            return;
        };

        let mut debugger_rx = Vec::new();
        let mut peer_alive = true;
        loop {
            match peer.read(&mut self.recv_scratch) {
                Ok(0) => {
                    peer_alive = false;
                    break;
                }
                Ok(n) => debugger_rx.extend_from_slice(&self.recv_scratch[..n]),
                Err(ref e) if e.kind() == ErrorKind::WouldBlock => break,
                Err(ref e) if e.kind() == ErrorKind::Interrupted => continue,
                Err(_) => {
                    peer_alive = false;
                    break;
                }
            }
        }

        let guest_tx = platform.take_uart_output();
        if !debugger_rx.is_empty() {
            platform.push_uart_input(&debugger_rx);
        }
        if !peer_alive {
            self.pending_tx.clear();
            eprintln!("kd-serial: debugger disconnected");
            return;
        }
        if pump_tx(&mut self.pending_tx, &guest_tx, Some(&mut peer), |line| eprintln!("{line}")) {
            self.peer = Some(peer);
        }
    }

    fn accept_if_needed(&mut self) {
        if self.peer.is_some() {
            return;
        }
        match self.listener.accept() {
            Ok((stream, _)) => {
                if stream.set_nonblocking(true).is_ok() {
                    eprintln!("kd-serial: debugger attached");
                    self.peer = Some(stream);
                }
            }
            Err(ref e) if e.kind() == ErrorKind::WouldBlock => {}
            Err(_) => {}
        }
    }
}

impl Drop for KdSerialBridge {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.path);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use bridgevm_hvf::platform_virt::{MmioOp, MmioOutcome};

    #[test]
    fn blocked_debugger_is_disconnected_once_at_tx_ceiling() {
        struct Blocked;
        impl Write for Blocked {
            fn write(&mut self, _: &[u8]) -> std::io::Result<usize> {
                Err(ErrorKind::WouldBlock.into())
            }
            fn flush(&mut self) -> std::io::Result<()> { Ok(()) }
        }
        let mut peer = Some(Blocked);
        let mut pending = Vec::new();
        let burst = vec![0; MAX_PENDING_TX / 4];
        let mut reports = Vec::new();
        for _ in 0..8 {
            if !pump_tx(&mut pending, &burst, peer.as_mut(), |line| reports.push(line.to_owned())) {
                peer = None;
            }
            assert!(pending.len() <= MAX_PENDING_TX, "KD TX exceeded fixed ceiling: {}", pending.len());
            assert!(pending.capacity() <= MAX_PENDING_TX);
        }
        assert!(peer.is_none(), "blocked debugger was not disconnected at TX ceiling");
        assert!(pending.is_empty());
        assert_eq!(reports, vec!["kd-serial: debugger disconnected: 1 MiB transmit backlog limit reached"]);
        assert!(!pump_tx(&mut pending, &burst, None::<&mut Blocked>, |_| panic!("no-peer disconnect reported")));
        assert!(pending.is_empty(), "no-peer TX was retained");
    }

    #[test]
    fn partial_write_and_backpressure_preserve_kd_bytes_once_in_order() {
        struct Backpressure { bytes: Vec<u8>, step: usize }
        impl Write for Backpressure {
            fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
                self.step += 1;
                match self.step {
                    1 => { self.bytes.extend_from_slice(&bytes[..2]); Ok(2) }
                    2 => Err(ErrorKind::WouldBlock.into()),
                    3 => Err(ErrorKind::Interrupted.into()),
                    _ => { self.bytes.extend_from_slice(bytes); Ok(bytes.len()) }
                }
            }
            fn flush(&mut self) -> std::io::Result<()> { Ok(()) }
        }
        let mut writer = Backpressure { bytes: Vec::new(), step: 0 };
        let mut pending = b"abcdef".to_vec();
        flush_pending(&mut pending, &mut writer).unwrap();
        assert_eq!(pending, b"cdef", "unaccepted KD suffix was lost");
        pending.extend_from_slice(b"gh");
        flush_pending(&mut pending, &mut writer).unwrap();
        flush_pending(&mut pending, &mut writer).unwrap();
        assert!(pending.is_empty());
        assert_eq!(writer.bytes, b"abcdefgh");
    }

    #[test]
    fn the_bridge_moves_bytes_both_ways_over_a_real_socket() {
        let path = std::env::temp_dir().join(format!("bridgevm-kd-{}.sock", std::process::id()));
        let mut bridge = KdSerialBridge::bind(&path).expect("bind kd bridge");
        let mut client = UnixStream::connect(&path).expect("connect debugger");
        client.write_all(b"\x62\x30").unwrap();
        let mut platform = VirtPlatform::new(Default::default());
        let mut mem = bridgevm_hvf::platform_virt::FlatGuestRam::new(0, 0);
        let uart = bridgevm_hvf::machine::UART.base;
        let mut uart_access = |op| platform.on_mmio(uart, op, &mut mem);
        for byte in *b"KD" {
            uart_access(MmioOp::Write { size: 1, value: byte.into() });
        }
        bridge.pump(&mut platform);
        let mut sent = [0; 2];
        client.read_exact(&mut sent).unwrap();
        assert_eq!(&sent, b"KD");
        for byte in [0x62, 0x30] {
            let read = platform.on_mmio(uart, MmioOp::Read { size: 1 }, &mut mem);
            assert_eq!(read, MmioOutcome::ReadValue(byte));
        }
    }
}
