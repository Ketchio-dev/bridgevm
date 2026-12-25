//! The host-side advance path must send reply-driven work and complete host I/O first.

use bridgevm_hvf::platform_virt::{MmioOp, MmioOutcome};
use crate::agent_console::agent_console_tests::tests::harness;
use crate::agent_console::*;
use std::path::PathBuf;

struct HostDirectory(PathBuf);
impl HostDirectory {
    fn new(label: &str) -> Self {
        for nonce in 0..128 {
            let path = std::env::temp_dir().join(format!(
                "bvagent-host-advance-{label}-{}-{nonce}",
                std::process::id()
            ));
            match std::fs::create_dir(&path) {
                Ok(()) => return Self(path),
                Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {}
                Err(error) => panic!("create owned host directory: {error}"),
            }
        }
        panic!("no fresh host directory available");
    }
}
impl Drop for HostDirectory {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn resident(directory: &HostDirectory, now: Instant) -> AgentConsoleHarness {
    let mut h = harness();
    h.start = now;
    h.state = AgentConsoleState::Service;
    h.service = true;
    h.last_send = Some(now);
    h.last_alive = Some(now);
    h.share = Some(ShareState::new(
        ShareSync::new(1024),
        directory.0.clone(),
        "C:\\share".into(),
        Duration::from_secs(1),
    ));
    h.share.as_mut().unwrap().last_poll = Some(now);
    h
}

fn advance(h: &mut AgentConsoleHarness, inbound: &str, now: Instant) -> Vec<String> {
    h.inbound_scratch.extend_from_slice(inbound.as_bytes());
    let mut sent = Vec::new();
    h.advance(now, &mut |bytes| {
        sent.push(String::from_utf8(bytes.to_vec()).unwrap())
    });
    sent
}

#[test]
fn advance_sends_every_chunk_and_end_before_completing_the_put() {
    let directory = HostDirectory::new("put");
    let now = Instant::now();
    let mut h = resident(&directory, now);
    let source: Vec<u8> = (0..SHARE_PUT_DATA_CHUNK_BYTES + 17)
        .map(|i| (i % 251) as u8)
        .collect();
    let path = base64_encode(b"C:\\share\\big.bin");
    h.queue
        .push_back(share_put_req("big.bin".into(), source.clone(), 1, None));
    assert_eq!(
        advance(&mut h, "", now),
        [format!("PUTBEG {path} {} 2\n", source.len())]
    );
    assert_eq!(
        advance(&mut h, "OK PUTBEG\n", now),
        [format!(
            "PUTDATA 0 {}\n{}\n",
            SHARE_PUT_DATA_CHUNK_BYTES.div_ceil(3) * 4,
            base64_encode(&source[..SHARE_PUT_DATA_CHUNK_BYTES])
        )]
    );
    assert_eq!(
        advance(&mut h, "OK PUTCHUNK 0\n", now),
        [format!(
            "PUTDATA 1 24\n{}\n",
            base64_encode(&source[SHARE_PUT_DATA_CHUNK_BYTES..])
        )]
    );
    assert_eq!(advance(&mut h, "OK PUTCHUNK 1\n", now), ["PUTEND 2\n"]);
    assert!(matches!(
        h.in_flight.as_ref(),
        Some((
            ServiceReq::SharePut {
                phase: SharePutPhase::End,
                ..
            },
            _
        ))
    ));
    assert!(advance(&mut h, &format!("PUTOK {path} {}\n", source.len()), now).is_empty());
    assert!(h.in_flight.is_none());
    assert!(h.queue.is_empty());
}

#[test]
fn advance_writes_the_completed_get_before_sending_queued_control() {
    let directory = HostDirectory::new("get");
    let now = Instant::now();
    let mut h = resident(&directory, now);
    let path = base64_encode(b"C:\\share\\received.txt");
    let content = b"guest result";
    h.queue.push_back(ServiceReq::ShareGet {
        name: "received.txt".into(),
    });
    assert_eq!(advance(&mut h, "", now), [format!("GETRANGE {path} 0 8388608\n")]);
    h.queue.push_back(ServiceReq::Ctl("PING".into()));
    h.inbound_scratch.extend_from_slice(
        format!(
            "GETBEG {path} {0} 1 0 {0} m1\nGETCHUNK 0 {1}\nGETEND 1\n",
            content.len(),
            base64_encode(content)
        )
        .as_bytes(),
    );
    let mut sent = Vec::new();
    h.advance(now, &mut |bytes| {
        assert_eq!(
            std::fs::read(directory.0.join("received.txt")).unwrap(),
            content,
            "wire send happened before the completed host write"
        );
        sent.push(bytes.to_vec());
    });
    assert_eq!(sent, [b"PING\n".to_vec()]);
    assert!(h.get_accum.is_none());
    assert!(
        matches!(h.in_flight.as_ref(), Some((ServiceReq::Ctl(command), _)) if command == "PING")
    );
}

fn handshake(service: bool, now: Instant) -> AgentConsoleHarness {
    let mut h = harness();
    h.start = now;
    h.timeout = Duration::from_secs(3600);
    h.service = service;
    h.commands = vec!["whoami".to_string()];
    h.state = AgentConsoleState::WaitingPong;
    h.last_ping = Some(now);
    h
}

#[test]
fn an_agent_restart_during_the_handshake_is_pinged_again() {
    let t0 = Instant::now();
    let mut h = handshake(true, t0);
    // While the PONG is owed.
    assert_eq!(advance(&mut h, "READY BRIDGEVM v3-share2\n", t0), ["PING\n"]);
    assert!(matches!(h.state, AgentConsoleState::WaitingPong));
    let sent = advance(&mut h, "PONG\n", t0);
    assert!(sent.len() == 1 && sent[0].starts_with("RUN "), "{sent:?}");
    assert!(matches!(h.state, AgentConsoleState::WaitingOut { index: 0 }));
    // While the whoami reply is owed: whoami goes again after the new PONG.
    assert_eq!(advance(&mut h, "READY BRIDGEVM v3-share2 agent=0123456789abcdef\n", t0), ["PING\n"]);
    assert!(matches!(h.state, AgentConsoleState::WaitingPong));
    let sent = advance(&mut h, "PONG\n", t0);
    assert!(sent.len() == 1 && sent[0].starts_with("RUN "), "{sent:?}");
}

#[test]
fn a_handshake_with_no_reply_is_asked_again() {
    let t0 = Instant::now();
    let mut h = handshake(true, t0);
    advance(&mut h, "PONG\n", t0);
    assert!(advance(&mut h, "", t0 + HANDSHAKE_REPLY_TIMEOUT - Duration::from_secs(1)).is_empty());
    assert_eq!(advance(&mut h, "", t0 + HANDSHAKE_REPLY_TIMEOUT), ["PING\n"]);
    assert!(matches!(h.state, AgentConsoleState::WaitingPong));
    // A PONG still owed is asked for again.
    assert_eq!(advance(&mut h, "", t0 + HANDSHAKE_REPLY_TIMEOUT + PING_INTERVAL), ["PING\n"]);

    // Outside the resident service a scripted command may run for minutes.
    let mut scripted = handshake(false, t0);
    advance(&mut scripted, "PONG\n", t0);
    assert!(advance(&mut scripted, "", t0 + HANDSHAKE_REPLY_TIMEOUT * 5).is_empty());
}

/// vioser in front of a real device: control-queue messages and the agent's WriteFile chains.
struct Vioser {
    dev: bridgevm_hvf::virtio_console::VirtioPciConsole,
    mem: bridgevm_hvf::platform_virt::FlatGuestRam,
    sent: [u16; 2],
}

impl Vioser {
    const DATA: u64 = 0x10000;
    const CONTROL: usize = 0;
    const AGENT: usize = 1;

    fn new() -> Self {
        use bridgevm_hvf::virtio_console::*;
        let mut guest = Self {
            dev: VirtioPciConsole::new(),
            mem: bridgevm_hvf::platform_virt::FlatGuestRam::new(0, 0x20000),
            sent: [0; 2],
        };
        // Reset, ACKNOWLEDGE | DRIVER, MULTIPORT + VERSION_1, FEATURES_OK.
        let mut setup = vec![(0x14, 1, 0), (0x14, 1, 3), (0x08, 4, 0), (0x0c, 4, 2)];
        setup.extend([(0x08, 4, 1), (0x0c, 4, 1), (0x14, 1, 11)]);
        for (slot, queue) in [QUEUE_CONTROL_TX, QUEUE_AGENT_TX].into_iter().enumerate() {
            let ring = Self::ring(slot);
            setup.extend([(0x16, 2, queue as u64), (0x18, 2, 8), (0x20, 8, ring)]);
            setup.extend([(0x28, 8, ring + 0x100), (0x30, 8, ring + 0x200), (0x1c, 2, 1)]);
        }
        setup.push((0x14, 1, 15)); // DRIVER_OK
        for (offset, size, value) in setup {
            let write = MmioOp::Write { size, value };
            let ack = guest.dev.access(offset, write, &mut guest.mem);
            assert_eq!(ack, MmioOutcome::WriteAck);
        }
        guest
    }

    fn ring(slot: usize) -> u64 {
        0x1000 * (slot as u64 + 1)
    }

    /// One device-readable chain on the control (PORT_OPEN) or the agent TX queue.
    fn send(&mut self, slot: usize, bytes: &[u8]) {
        use bridgevm_hvf::fwcfg::GuestMemoryMut;
        let ring = Self::ring(slot);
        let entry = self.sent[slot] % 8;
        let mut desc = Self::DATA.to_le_bytes().to_vec();
        desc.extend_from_slice(&(bytes.len() as u32).to_le_bytes());
        desc.extend_from_slice(&[0; 4]);
        self.sent[slot] = self.sent[slot].wrapping_add(1);
        assert!(self.mem.write_bytes(Self::DATA, bytes));
        assert!(self.mem.write_bytes(ring + u64::from(entry) * 16, &desc));
        assert!(self.mem.write_bytes(ring + 0x104 + u64::from(entry) * 2, &entry.to_le_bytes()));
        assert!(self.mem.write_bytes(ring + 0x102, &self.sent[slot].to_le_bytes()));
        assert!(self.dev.poll(&mut self.mem));
    }

    /// PORT_OPEN (event 6) for the agent port (id 1): vioser opens or closes the agent's handle.
    fn agent_port_open(&mut self, open: bool) {
        let mut control = 1u32.to_le_bytes().to_vec();
        control.extend_from_slice(&6u16.to_le_bytes());
        control.extend_from_slice(&u16::from(open).to_le_bytes());
        self.send(Self::CONTROL, &control);
    }
}

/// The service thread's step: drain the device, take the bytes, advance.
fn drain_and_advance(h: &mut AgentConsoleHarness, guest: &mut Vioser, now: Instant) -> Vec<String> {
    let mut rx = Vec::new();
    guest.dev.drain_inbound_into(&mut rx);
    h.take_inbound(&mut rx);
    advance(h, "", now)
}

#[test]
fn a_killed_agents_torn_line_does_not_swallow_the_new_agents_ready() {
    let directory = HostDirectory::new("torn");
    let now = Instant::now();
    let mut h = resident(&directory, now);
    let command = "type C:\\big.log".to_string();
    h.queue.push_back(ServiceReq::Ctl(command.clone()));
    let sent = advance(&mut h, "", now);
    assert!(sent.len() == 1 && sent[0].starts_with("RUN "), "{sent:?}");

    // The reply's OUTCHUNK line leaves in 32 KiB writes (Write-Bytes); the
    // agent is killed after the first, so its line never ends.
    let mut guest = Vioser::new();
    let total = 2 * COMMAND_OUTPUT_CHUNK_BYTES;
    let chunk = base64_encode(&[b'x'; COMMAND_OUTPUT_CHUNK_BYTES]);
    let chunk = format!("OUTCHUNK 0 {chunk}\n");
    guest.send(Vioser::AGENT, format!("OUTBEG 0 {total} 2\n").as_bytes());
    guest.send(Vioser::AGENT, &chunk.as_bytes()[..32 * 1024]);
    drain_and_advance(&mut h, &mut guest, now);

    // vioser closes the dead agent's handle; its task starts a new agent, which opens the port
    // and says READY.
    guest.agent_port_open(false);
    guest.agent_port_open(true);
    guest.send(Vioser::AGENT, b"READY GUEST v3-share2\n");
    drain_and_advance(&mut h, &mut guest, now);
    assert!(
        !matches!(h.in_flight.as_ref(), Some((ServiceReq::Ctl(c), _)) if *c == command),
        "the dead agent's command still holds the lockstep wire"
    );
    assert!(h.framer.pending.is_empty());
}
