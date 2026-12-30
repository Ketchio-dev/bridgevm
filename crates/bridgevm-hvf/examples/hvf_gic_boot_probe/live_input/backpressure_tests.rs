use super::{InputControlFile, LiveInputCommand, LiveInputController, MAX_PENDING_COMMANDS};
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::PathBuf;
use std::time::{SystemTime, UNIX_EPOCH};
use std::sync::atomic::{AtomicU64, Ordering};
struct Fixture {
    input: LiveInputController,
    path: PathBuf,
}

impl Fixture {
    fn new(contents: &str) -> Self {
        let nonce = { static NEXT: AtomicU64 = AtomicU64::new(0); (SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos(), NEXT.fetch_add(1, Ordering::Relaxed)) };
        let path = std::env::temp_dir().join(format!("bridgevm-input-backpressure-{}-{}-{}", std::process::id(), nonce.0, nonce.1));
        let mut file = OpenOptions::new().write(true).create_new(true).open(&path).unwrap();
        file.write_all(contents.as_bytes()).unwrap();
        Self {
            input: LiveInputController::new(Some(InputControlFile::from_path(path.clone()))),
            path,
        }
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.path);
    }
}

#[test]
fn queued_capacity_preserves_every_later_key_and_crlf_offset() {
    let contents: String = (0..130).map(|i| format!("KEY text:k{i}\r\n")).collect();
    let mut fixture = Fixture::new(&contents);
    let mut observed = Vec::new();
    for _ in 0..3 {
        fixture.input.read_new_commands();
        assert!(fixture.input.pending.len() <= MAX_PENDING_COMMANDS);
        while let Some(command) = fixture.input.pending.pop_front() {
            match command {
                LiveInputCommand::Key(value) => observed.push(value),
                _ => panic!("unexpected command"),
            }
        }
    }
    assert_eq!(observed, (0..130).map(|i| format!("text:k{i}")).collect::<Vec<_>>());
    assert_eq!(fixture.input.offset, contents.len() as u64);
}

#[test]
fn full_busy_queue_does_not_advance_file_cursor_or_drop_later_input() {
    let contents = "KEY enter\n".repeat(65);
    let mut fixture = Fixture::new(&contents);
    fixture.input.read_new_commands();
    assert_eq!(fixture.input.pending.len(), MAX_PENDING_COMMANDS);
    let offset = fixture.input.offset;
    assert_eq!(offset, ("KEY enter\n".len() * 64) as u64);
    fixture.input.read_new_commands();
    assert_eq!(fixture.input.offset, offset);
    assert_eq!(fs::read(&fixture.path).unwrap(), contents.as_bytes());
    fixture.input.pending.pop_front();
    fixture.input.read_new_commands();
    assert_eq!(fixture.input.pending.len(), MAX_PENDING_COMMANDS);
    assert_eq!(fixture.input.offset, contents.len() as u64);
}

/// A guest that reads no keyboard must not keep the window from resizing, a
/// disc from changing or a save from starting.
#[test]
fn lines_that_are_not_input_are_read_past_a_full_queue_once_and_in_order() {
    let mut contents = "KEY enter\n".repeat(65);
    contents += "RESIZE 800x600\r\nPOINTER click:1x1\nDISC insert /a.iso\nDISC eject\nSAVE /s\nSNAPSHOT x\n";
    let mut fixture = Fixture::new(&contents);
    fixture.input.read_new_commands();
    fixture.input.read_new_commands();
    let ahead: Vec<_> = fixture.input.pending.drain(MAX_PENDING_COMMANDS..).collect();
    assert!(
        matches!(&ahead[..], [
            LiveInputCommand::Resize { width: 800, height: 600, scale: None },
            LiveInputCommand::Disc(Some(_)),
            LiveInputCommand::Disc(None),
            LiveInputCommand::Save(_),
        ]),
        "{ahead:?}"
    );
    fixture.input.pending.clear();
    fixture.input.read_new_commands();
    let rest: Vec<_> = fixture.input.pending.drain(..).collect();
    assert!(
        matches!(&rest[..], [
            LiveInputCommand::Key(_),
            LiveInputCommand::Pointer(_),
            LiveInputCommand::Snapshot(_),
        ]),
        "{rest:?}"
    );
}

#[test]
fn mute_lines_reach_the_installed_output_once_without_waking_the_guest() {
    use crate::xhci_hid_input::test_support::{program_xhci_bar0, write_xhci_bar0};
    use bridgevm_hvf::hda::HdaPcmSink;
    use bridgevm_hvf::platform_virt::{
        FlatGuestRam, MmioOp, VirtPlatform, VirtPlatformConfig, VirtPlatformDeviceConfig,
    };
    use std::sync::{Arc, Mutex};
    use std::time::Instant;

    struct Output(Arc<Mutex<Vec<bool>>>, Arc<Mutex<Vec<u8>>>);
    impl HdaPcmSink for Output {
        fn write_pcm(&mut self, _: &[u8], _: u32, _: u8, _: u8) {
            panic!("mute must not advance DMA");
        }
        fn set_muted(&mut self, muted: bool) -> bool {
            self.0.lock().unwrap().push(muted);
            true
        }
        fn set_volume(&mut self, percent: u8) -> bool {
            self.1.lock().unwrap().push(percent);
            true
        }
    }

    let mut platform = VirtPlatform::new_with_config(VirtPlatformConfig {
        fdt: Default::default(),
        devices: VirtPlatformDeviceConfig {
            hda_present: true,
            ..Default::default()
        },
    });
    let changes = Arc::new(Mutex::new(Vec::new()));
    let volumes = Arc::new(Mutex::new(Vec::new()));
    platform.set_hda_pcm_sink(Some(Box::new(Output(Arc::clone(&changes), Arc::clone(&volumes)))));
    let mut mem = FlatGuestRam::new(bridgevm_hvf::machine::RAM_BASE, 0);
    platform.add_wake_button(1, false);
    program_xhci_bar0(&mut platform, &mut mem);
    let unmask = MmioOp::Write { size: 1, value: 1 };
    platform.on_mmio(bridgevm_hvf::machine::GPIO.base + 0x410, unmask, &mut mem);
    write_xhci_bar0(&mut platform, &mut mem, 0x40, 4, 1 << 8); // xHCI SAVE_STATE
    assert!(platform.guest_asleep());

    let mut fixture = Fixture::new("MUTE on\r\nMUTE 1\nVOLUME 24\nVOLUME 101\nMUTE off now\nMUTE off\nVOLUME 0\n");
    for _ in 0..2 {
        fixture
            .input
            .tick(&mut platform, &mut mem, Instant::now(), true);
    }
    assert_eq!(*changes.lock().unwrap(), [true, false]);
    assert_eq!(*volumes.lock().unwrap(), [24, 0]);
    assert!(fixture.input.pending.is_empty());
    assert!(platform.take_pending_spi_levels().is_empty());
    assert_eq!(platform.pending_keyboard_reports(), 0);
    assert!(!platform.has_pending_pointer_reports());

    platform.set_hda_pcm_sink(None);
    assert!(!platform.set_hda_output_muted(true));
    fixture.input.push_line("MUTE on");
    fixture
        .input
        .apply_pending(&mut platform, &mut mem, Instant::now());
    assert_eq!(*changes.lock().unwrap(), [true, false]);
}

#[test]
fn netlink_changes_only_the_cable_while_the_guest_sleeps() {
    use crate::xhci_hid_input::test_support::{program_xhci_bar0, write_xhci_bar0};
    use bridgevm_hvf::platform_virt::{
        FlatGuestRam, MmioOp, MmioOutcome, VirtPlatform, VirtPlatformConfig, VirtioNetBackendKind,
    };
    use bridgevm_hvf::{machine, pcie};

    let mut config = VirtPlatformConfig::new(Default::default());
    config.devices.virtio_net_present = true;
    config.devices.virtio_net_backend = VirtioNetBackendKind::Loopback;
    let mut platform = VirtPlatform::new_with_config(config);
    let mut mem = FlatGuestRam::new(machine::RAM_BASE, 0);
    // Map BAR4 to read the same link status as the guest driver.
    let cfg = machine::PCIE_ECAM.base + (u64::from(pcie::VIRTIO_NET_BDF.1) << 15);
    let bar = machine::PCIE_MMIO_32.base + 0x4_0000;
    let enable = u64::from(pcie::CMD_MEMORY_SPACE);
    for (reg, size, value) in [
        (pcie::REG_BAR0 + 4 * 4, 4, bar),
        (pcie::REG_COMMAND_STATUS, 2, enable),
    ] {
        let op = MmioOp::Write { size, value };
        platform.on_mmio(cfg + u64::from(reg), op, &mut mem);
    }
    platform.add_wake_button(1, false);
    program_xhci_bar0(&mut platform, &mut mem);
    let unmask = MmioOp::Write { size: 1, value: 1 };
    platform.on_mmio(machine::GPIO.base + 0x410, unmask, &mut mem);
    write_xhci_bar0(&mut platform, &mut mem, 0x40, 4, 1 << 8);
    assert!(platform.guest_asleep());

    for (line, status) in [("NETLINK down", 0), ("NETLINK up", 1)] {
        let mut fixture = Fixture::new(&format!("NETLINK\nNETLINK UP\n{line} now\n{line}\r\n"));
        let input = &mut fixture.input;
        input.read_new_commands();
        assert_eq!(input.pending.len(), 1);
        input.apply_pending(&mut platform, &mut mem, std::time::Instant::now());
        assert!(input.pending.is_empty());
        let link = platform.on_mmio(bar + 0x2006, MmioOp::Read { size: 2 }, &mut mem);
        assert_eq!(link, MmioOutcome::ReadValue(status));
        assert!(platform.take_pending_spi_levels().is_empty());
        assert_eq!(platform.pending_keyboard_reports(), 0);
        assert!(!platform.has_pending_pointer_reports());
    }
}

#[test]
fn pointer_release_behind_full_keyboard_queue_remains_deliverable() {
    let contents = "KEY enter\n".repeat(64) + "POINTER release:10x20\n";
    let mut fixture = Fixture::new(&contents);
    fixture.input.read_new_commands();
    assert_eq!(fixture.input.pending.len(), MAX_PENDING_COMMANDS);
    assert!(fixture.input.pending.iter().all(|command| matches!(command, LiveInputCommand::Key(_))));
    fixture.input.pending.pop_front();
    fixture.input.read_new_commands();
    assert!(matches!(fixture.input.pending.back(), Some(LiveInputCommand::Pointer(value)) if value == "release:10x20"));
    assert_eq!(fixture.input.pending.len(), MAX_PENDING_COMMANDS);
    assert_eq!(fixture.input.offset, contents.len() as u64);
}
