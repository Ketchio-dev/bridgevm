//! A Linux guest's agent port: its name, and nothing sent before it is open.

use super::super::*;

#[test]
fn the_linux_port_has_the_agents_name_and_takes_nothing_until_it_is_open() {
    let mut dev = VirtioPciConsole::new();
    dev.use_linux_ports();
    dev.reset_runtime_state();
    let console = &mut dev.console;
    console.handle_control_tx(&Control::new(1, VIRTIO_CONSOLE_PORT_READY, 1).bytes());
    let name = console.pending_control[0].as_slice();
    assert_eq!(&name[CONTROL_LEN..], b"org.qemu.guest_agent.0");
    assert_eq!(name[..4], 1u32.to_le_bytes());

    console.agent_send(b"early");
    assert!(console.host_to_guest.is_empty());
    console.handle_control_tx(&Control::new(1, VIRTIO_CONSOLE_PORT_OPEN, 1).bytes());
    console.agent_send(b"sync");
    assert_eq!(console.host_to_guest, *b"sync");
}

#[test]
fn a_linux_guest_has_the_clipboard_port_and_an_older_saved_one_resumes_without_it() {
    let mut dev = VirtioPciConsole::new();
    dev.use_linux_ports();
    dev.reset_runtime_state();
    assert_eq!(
        (dev.console.port_count(), dev.console.queue_count()),
        (3, 8)
    );
    dev.console
        .handle_control_tx(&Control::new(2, VIRTIO_CONSOLE_PORT_READY, 1).bytes());
    let name = dev.console.pending_control[0].as_slice();
    assert_eq!(&name[CONTROL_LEN..], b"com.redhat.spice.0");
    dev.clipboard_send(b"early");
    dev.console
        .handle_control_tx(&Control::new(2, VIRTIO_CONSOLE_PORT_OPEN, 1).bytes());
    dev.clipboard_send(b"grab");
    let mut out = Vec::new();
    dev.drain_clipboard_into(&mut out);
    dev.console.clipboard_write(b"text");

    let mut resumed = VirtioPciConsole::new();
    resumed.use_linux_ports();
    resumed.restore_state(&dev.snapshot_state());
    assert_eq!(resumed.console.clipboard_to_guest, *b"grab");
    out.clear();
    resumed.drain_clipboard_into(&mut out);
    assert_eq!(out, b"\x04\0\0\0text");

    // Saved before BridgeVM had the port, as a Windows VM still is.
    let saved = VirtioPciConsole::new().snapshot_state();
    resumed.restore_state(&saved);
    assert_eq!(
        (resumed.console.port_count(), resumed.console.queue_count()),
        (2, 6)
    );
}

#[test]
fn a_guest_that_does_not_read_or_has_no_clipboard_port_fills_no_memory() {
    let close = Control::new(2, VIRTIO_CONSOLE_PORT_OPEN, 0).bytes();
    let mut windows = VirtioPciConsole::new();
    windows.console.handle_control_tx(&close);
    assert!(windows.console.clipboard_inbound.is_empty());

    let mut dev = VirtioPciConsole::new();
    dev.use_linux_ports();
    dev.reset_runtime_state();
    dev.console
        .handle_control_tx(&Control::new(2, VIRTIO_CONSOLE_PORT_OPEN, 1).bytes());
    for _ in 0..10 {
        dev.clipboard_send(&vec![0; 8 << 20]);
    }
    assert_eq!(dev.console.clipboard_to_guest.len(), 16 << 20);
    for _ in 0..10 {
        dev.console.handle_control_tx(&close);
    }
    assert_eq!(dev.console.clipboard_inbound, [0; 4]);
}
