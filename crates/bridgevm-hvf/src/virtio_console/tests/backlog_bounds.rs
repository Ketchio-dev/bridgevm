use super::super::agent_inbound::MAX_HOST_INBOUND_LEN;
use super::super::*;
use super::helpers::*;
use super::ready_queue::*;

const RING: u16 = 8;

fn ring_with_repeated_chain(
    dev: &mut VirtioPciConsole,
    mem: &mut TestMem,
    queue: u16,
    data: u64,
    len: u32,
) -> (u64, u64) {
    let (desc, avail, used) = (0x4000_1000, 0x4000_2000, 0x4000_3000);
    setup_ready_queue(dev, mem, queue, desc, avail, used, queue);
    for slot in 0..RING {
        write_desc(mem, desc, slot, data, len, 0, 0);
        mem.write(avail + 4 + u64::from(slot) * 2, &slot.to_le_bytes());
    }
    (avail, used)
}

fn kick(dev: &mut VirtioPciConsole, mem: &mut TestMem, queue: u16, avail: u64, idx: u16) {
    mem.write(avail + 2, &idx.to_le_bytes());
    pci_write(dev, PCI_NOTIFY_CFG_OFFSET + u64::from(queue) * 4, 4, 0, mem);
}

#[test]
fn device_ready_flood_without_control_rx_buffers_keeps_a_bounded_backlog() {
    let mut dev = VirtioPciConsole::new();
    let mut mem = TestMem::new(0x4000_0000, 0x10000);
    let data = 0x4000_8000;
    mem.write(data, &control_bytes(0, VIRTIO_CONSOLE_DEVICE_READY, 1));
    let queue = QUEUE_CONTROL_TX as u16;
    let (avail, _) = ring_with_repeated_chain(&mut dev, &mut mem, queue, data, 8);

    let mut idx = 0u16;
    for _ in 0..1000 {
        idx = idx.wrapping_add(RING);
        kick(&mut dev, &mut mem, queue, avail, idx);
    }

    // Every chain was consumed, but the undeliverable DEVICE_ADD replies stop
    // queueing at the backlog bound instead of growing per guest message.
    assert_eq!(
        dev.stats().queues[QUEUE_CONTROL_TX].used_produced,
        1000 * u64::from(RING)
    );
    assert_eq!(dev.stats().pending_control, MAX_PENDING_CONTROL_MESSAGES);
}

#[test]
fn undrained_agent_tx_stops_consuming_at_the_inbound_bound_and_resumes() {
    let mut dev = VirtioPciConsole::new();
    let mut mem = TestMem::new(0x4000_0000, 0x20000);
    let data = 0x4000_8000;
    let chunk = 64 * 1024;
    mem.write(data, &vec![b'x'; chunk]);
    let queue = QUEUE_AGENT_TX as u16;
    let (avail, _) = ring_with_repeated_chain(&mut dev, &mut mem, queue, data, chunk as u32);

    let mut idx = 0u16;
    for _ in 0..1000 {
        idx = idx.wrapping_add(RING);
        kick(&mut dev, &mut mem, queue, avail, idx);
    }

    // Consumption stops once the bound is reached; the rest stays in the ring.
    let chains_to_fill = MAX_HOST_INBOUND_LEN / chunk;
    assert_eq!(dev.stats().host_inbound_len, MAX_HOST_INBOUND_LEN);
    assert_eq!(
        dev.stats().queues[QUEUE_AGENT_TX].used_produced,
        chains_to_fill as u64
    );

    // Draining the host side lets the next poll consume the waiting chains.
    let mut out = Vec::new();
    dev.drain_inbound_into(&mut out);
    assert_eq!(out.len(), MAX_HOST_INBOUND_LEN);
    assert!(dev.console.poll(&mut mem));
    assert_eq!(
        dev.stats().queues[QUEUE_AGENT_TX].used_produced,
        chains_to_fill as u64 + u64::from(RING)
    );
}

#[test]
fn an_agent_write_over_64_kib_reaches_the_host_whole() {
    // vioser hands each WriteFile over as one chain: a 48 KiB guest clipboard
    // is one 65,542-byte CLIP line, which the old 64 KiB bound dropped.
    let mut dev = VirtioPciConsole::new();
    let mut mem = TestMem::new(0x4000_0000, 0x40000);
    let line: Vec<u8> = (0..100 * 1024).map(|i| b'A' + (i % 26) as u8).collect();
    let queue = QUEUE_AGENT_TX as u16;
    let (avail, _) =
        ring_with_repeated_chain(&mut dev, &mut mem, queue, 0x4000_8000, line.len() as u32);
    mem.write(0x4000_8000, &line);
    kick(&mut dev, &mut mem, queue, avail, 1);
    assert_eq!(dev.take_inbound(), line);
    assert_eq!(dev.stats().agent_tx_dropped, 0);
}

#[test]
fn an_agent_write_over_the_bound_is_counted_not_silently_lost() {
    let mut dev = VirtioPciConsole::new();
    let mut mem = TestMem::new(0x4000_0000, 0x10000);
    let queue = QUEUE_AGENT_TX as u16;
    let len = (MAX_AGENT_MESSAGE_LEN + 1) as u32;
    let (avail, _) = ring_with_repeated_chain(&mut dev, &mut mem, queue, 0x4000_8000, len);
    kick(&mut dev, &mut mem, queue, avail, 1);
    assert!(dev.take_inbound().is_empty());
    assert_eq!(dev.stats().agent_tx_dropped, 1);
    assert_eq!(
        dev.stats().queues[QUEUE_AGENT_TX].used_produced,
        1,
        "the chain is still returned"
    );
}

#[test]
fn a_long_host_message_fills_every_posted_buffer_at_once() {
    // One buffer per poll made each 4 KiB of a shared file cost Windows an
    // interrupt and a doorbell.
    let mut dev = VirtioPciConsole::new();
    let mut mem = TestMem::new(0x4000_0000, 0x10000);
    let queue = QUEUE_AGENT_RX as u16;
    let (desc, avail, used) = (0x4000_1000, 0x4000_2000, 0x4000_3000);
    setup_ready_queue(&mut dev, &mut mem, queue, desc, avail, used, queue);
    for slot in 0..RING {
        let data = 0x4000_8000 + u64::from(slot) * 16;
        write_desc(&mut mem, desc, slot, data, 16, DESC_F_WRITE, 0);
        mem.write(avail + 4 + u64::from(slot) * 2, &slot.to_le_bytes());
    }
    mem.write(avail + 2, &RING.to_le_bytes());
    let message: Vec<u8> = (0..16 * RING as u8 + 40).collect();
    dev.agent_send(&message);
    assert!(dev.poll(&mut mem));
    let filled = 16 * usize::from(RING);
    assert_eq!(mem.read(0x4000_8000, filled), message[..filled]);
    assert_eq!(dev.stats().host_to_guest_len, 40, "the rest waits");
    assert_eq!(mem.read(used + 2, 2), RING.to_le_bytes());
}
