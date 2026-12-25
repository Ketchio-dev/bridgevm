//! A Linux guest's agent port: its name, and nothing sent before it is open.

use super::super::*;

#[test]
fn the_linux_port_has_the_agents_name_and_takes_nothing_until_it_is_open() {
    let mut dev = VirtioPciConsole::new();
    dev.use_qemu_guest_agent_port();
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
