use std::collections::VecDeque;
use std::path::PathBuf;
use std::sync::OnceLock;
use std::time::{Duration, Instant};
use bridgevm_hvf::xhci::GamepadReport;

#[path = "input_control_file.rs"]
mod input_control_file;
pub(crate) use input_control_file::InputControlFile;
pub(crate) const POLL_INTERVAL: Duration = Duration::from_millis(16);
const MAX_PENDING_COMMANDS: usize = 64;
use line_frames::MAX_COMMAND_BYTES;
const MAX_READ_BYTES_PER_TICK: u64 = 1024 * 1024;
const COMPACT_AFTER_BYTES: u64 = 1024 * 1024;
/// When the VMM opened its live-input channel; the `t=` of `BVPOWER` lines.
static STARTED: OnceLock<Instant> = OnceLock::new();
#[cfg(test)]
#[path = "live_input/backpressure_tests.rs"]
mod backpressure_tests;
#[path = "live_input/control_reader.rs"]
mod control_reader;
#[path = "live_input/tick_adapter.rs"]
mod tick_adapter;
#[path = "live_input/device_apply.rs"]
mod device_apply;
#[cfg(test)]
#[path = "live_input/host_prepare_tests.rs"]
mod host_prepare_tests;
#[cfg(test)]
#[path = "live_input/identity_tests.rs"]
mod identity_tests;
#[cfg(test)]
#[path = "live_input/input_order_tests.rs"]
mod input_order_tests;
#[path = "live_input/key_actions.rs"]
mod key_actions;
#[cfg(test)]
#[path = "live_input/key_hold_tests.rs"]
mod key_hold_tests;
#[path = "live_input/line_frames.rs"]
mod line_frames;
#[path = "live_input/report_order.rs"]
mod report_order;
#[cfg(test)]
#[path = "live_input/pointer_gesture_tests.rs"]
mod pointer_gesture_tests;
#[cfg(test)]
#[path = "live_input/restart_replay_tests.rs"]
mod restart_replay_tests;
#[path = "live_input/restart_resume.rs"]
mod restart_resume;
enum LiveInputCommand {
    Key(String),
    Pointer(String),
    Gamepad(GamepadReport),
    Resize {
        width: u32,
        height: u32,
        scale: Option<u32>,
    },
    /// The second display's size; the app asks the agent for the mode (DISPLAY2).
    ResizeSecond(u32, u32),
    Snapshot(String),
    /// A disc image for the drive, or none to take the disc out.
    Disc(Option<PathBuf>),
    /// Silence this VM's host playback only.
    Mute(bool),
    Volume(u8),
    /// Connect or disconnect the existing network cable for this boot.
    NetLink(bool),
    /// One press of the ACPI power button; needs no guest agent. With `true`
    /// the power-off it leads to restarts the VM (`restarts`).
    PowerButton(bool),
    /// A hard reset of the VM, the way a guest PSCI SYSTEM_RESET ends a boot;
    /// needs no guest agent. The run loop takes it (`take_host_reset`).
    Reset,
    /// Stop (`Pause(true)`) or continue every vCPU; the run loop takes it
    /// (`take_host_pause`, pause_gate.rs).
    Pause(bool),
    /// Save the VM to its suspend file and end (`take_host_suspend`, suspend.rs).
    Suspend,
    /// Save the running VM and copies of its disk and UEFI variables into this
    /// directory, then run on (`take_host_save`, suspend.rs).
    Save(PathBuf),
}

impl std::fmt::Debug for LiveInputCommand {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            // Diagnostics must never persist typed text or individual keys.
            Self::Key(_) => f.write_str("Key(<redacted>)"),
            Self::Pointer(value) => f.debug_tuple("Pointer").field(value).finish(),
            Self::Gamepad(_) => f.write_str("Gamepad"),
            Self::Resize {
                width,
                height,
                scale,
            } => f
                .debug_struct("Resize")
                .field("width", width)
                .field("height", height)
                .field("scale", scale)
                .finish(),
            Self::ResizeSecond(width, height) => f.debug_tuple("ResizeSecond").field(width).field(height).finish(),
            Self::Snapshot(label) => f.debug_tuple("Snapshot").field(label).finish(),
            Self::Disc(path) => f.debug_tuple("Disc").field(path).finish(),
            Self::Mute(muted) => f.debug_tuple("Mute").field(muted).finish(),
            Self::Volume(percent) => f.debug_tuple("Volume").field(percent).finish(),
            Self::NetLink(up) => f.debug_tuple("NetLink").field(up).finish(),
            Self::PowerButton(restart) => f.debug_tuple("PowerButton").field(restart).finish(),
            Self::Reset => f.write_str("Reset"),
            Self::Pause(paused) => f.debug_tuple("Pause").field(paused).finish(),
            Self::Suspend => f.write_str("Suspend"),
            Self::Save(path) => f.debug_tuple("Save").field(path).finish(),
        }
    }
}

impl LiveInputCommand {
    fn is_pointer_move(&self) -> bool {
        matches!(self, Self::Pointer(value) if value.starts_with("move:"))
    }

    /// Moves only: a button or the wheel must keep its place among the keys.
    fn is_plain_move(&self) -> bool {
        matches!(self, Self::Pointer(value) if value
            .split([',', ' ', '\t'])
            .all(|token| token.is_empty() || token.starts_with("move:")))
    }

    fn is_power_button(&self) -> bool {
        matches!(self, Self::PowerButton(_))
    }

    fn is_reset(&self) -> bool {
        matches!(self, Self::Reset)
    }

    fn is_suspend(&self) -> bool {
        matches!(self, Self::Suspend)
    }

    /// Taken by the run loop, never applied to a device.
    fn is_run_control(&self) -> bool {
        matches!(self, Self::Reset | Self::Pause(_) | Self::Save(_))
    }

    /// Input, and the checkpoint that shows its effect, keep their place in
    /// the control file. Every other line may be read ahead of them.
    fn keeps_place(line: &str) -> bool {
        ["KEY ", "POINTER ", "SNAPSHOT "]
            .iter()
            .any(|verb| line.starts_with(verb))
    }

    /// `None` for a line that is not a command, after saying so.
    fn parse(line: &str) -> Option<Self> {
        Some(if let Some(value) = line.strip_prefix("KEY ") {
            Self::Key(value.to_string())
        } else if let Some(value) = line.strip_prefix("POINTER ") {
            Self::Pointer(value.to_string())
        } else if let Some(value) = line.strip_prefix("GAMEPAD ") {
            Self::Gamepad(parse_gamepad(value)?)
        } else if let Some(value) = line.strip_prefix("RESIZE ") {
            let Some((width, height, scale)) = parse_resize(value) else {
                eprintln!("live input rejected: kind=resize parse_error");
                return None;
            };
            Self::Resize {
                width,
                height,
                scale,
            }
        } else if let Some(value) = line.strip_prefix("RESIZE2 ") {
            let Some((width, height, None)) = parse_resize(value) else {
                eprintln!("live input rejected: kind=resize2 parse_error");
                return None;
            };
            Self::ResizeSecond(width, height)
        } else if let Some(value) = line.strip_prefix("SNAPSHOT ") {
            let label = value.trim();
            if label.is_empty() {
                eprintln!("live input rejected: kind=snapshot empty_label");
                return None;
            }
            Self::Snapshot(label.to_string())
        } else if let Some(directory) = line.strip_prefix("SAVE ") {
            Self::Save(directory.into())
        } else if let Some(path) = line.strip_prefix("DISC insert ") {
            Self::Disc(Some(path.into()))
        } else if let Some(value) = line.strip_prefix("VOLUME ") {
            Self::Volume(value.parse::<u8>().ok().filter(|n| *n <= 100)?)
        } else {
            match line {
                "POWERBUTTON" => Self::PowerButton(false),
                "POWERBUTTON restart" => Self::PowerButton(true),
                "RESET" => Self::Reset,
                "PAUSE" => Self::Pause(true),
                "RESUME" => Self::Pause(false),
                "SUSPEND" => Self::Suspend,
                "DISC eject" => Self::Disc(None),
                "MUTE on" => Self::Mute(true),
                "MUTE off" => Self::Mute(false),
                "NETLINK down" => Self::NetLink(false),
                "NETLINK up" => Self::NetLink(true),
                _ => {
                    eprintln!("live input rejected: unknown_command");
                    return None;
                }
            }
        })
    }
}

/// A USB gamepad sample, independent of the ordered mouse and keyboard stream.
fn parse_gamepad(value: &str) -> Option<GamepadReport> {
    let mut fields = value.split_ascii_whitespace();
    let buttons = fields.next()?.parse().ok()?;
    let hat = fields.next()?.parse().ok()?;
    let mut axes = [0; 6];
    for axis in &mut axes {
        *axis = fields.next()?.parse().ok()?;
    }
    if fields.next().is_some() { return None; }
    GamepadReport::new(buttons, hat, axes)
}

/// `WxH`, optionally `@P`: a Windows display scale in percent.
fn parse_resize(value: &str) -> Option<(u32, u32, Option<u32>)> {
    let (size, scale) = match value.split_once('@') {
        Some((size, scale)) => {
            let scale: u32 = scale.trim().parse().ok()?;
            (size, Some(scale))
        }
        None => (value, None),
    };
    if scale.is_some_and(|p| !crate::agent_console::DESKTOP_SCALES.contains(&p)) {
        return None;
    }
    let (w, h) = size.trim().split_once('x')?;
    Some((w.trim().parse().ok()?, h.trim().parse().ok()?, scale))
}

pub struct LiveInputController {
    source: Option<InputControlFile>,
    offset: u64,
    lines: line_frames::InputLines,
    pending: VecDeque<LiveInputCommand>,
    accepted_pointer_moves: u64,
    next_poll: Instant,
    /// File offset up to which a full-queue read-ahead already queued every
    /// line that need not keep its place behind input.
    host_scanned_to: u64,
    order: report_order::ReportOrder,
    /// A SUSPEND was read; whether the input before it is done with.
    suspend: Option<bool>,
    /// A press waiting for `power_button_from`, and whether it is for a restart.
    power_button: Option<bool>,
    power_button_from: Option<Instant>,
    /// When the last power button press asked for a restart.
    restart_pressed: Option<Instant>,
}

impl LiveInputController {
    pub fn from_env() -> Self {
        Self::new(InputControlFile::from_env())
    }

    fn new(mut source: Option<InputControlFile>) -> Self {
        STARTED.get_or_init(Instant::now);
        Self {
            offset: restart_resume::initial_offset(source.as_mut()),
            source,
            lines: Default::default(),
            host_scanned_to: 0,
            order: Default::default(),
            suspend: None,
            power_button: None,
            power_button_from: None,
            restart_pressed: None,
            pending: VecDeque::new(),
            accepted_pointer_moves: 0,
            next_poll: Instant::now(),
        }
    }

    /// Without a control file, whatever other tests put in the environment.
    #[cfg(test)]
    pub(crate) fn without_file() -> Self {
        Self::new(None)
    }

    /// One append can queue many commands, and even the final tap can leave a
    /// paced key-up. An idle desktop need not cause another vCPU0 exit.
    pub fn followup(&self, platform: &bridgevm_hvf::platform_virt::VirtPlatform) -> Option<(u64, usize, usize)> {
        let reports = platform.pending_keyboard_reports();
        // A writer can still own the flock when its write wakes us. The
        // unlock won't generate another vnode event.
        let busy = self.source.as_ref().is_some_and(|file| file.writer_busy);
        (busy || !self.pending.is_empty() || reports != 0)
            .then_some((self.offset, self.pending.len(), reports))
    }

    pub fn poll_due(&self, now: Instant) -> bool {
        self.source.is_some() && now >= self.next_poll
    }

    /// Read and queue host input without a platform or guest-memory borrow.
    /// A busy writer defers only this read; already queued device work can run.
    pub fn prepare_tick(&mut self, now: Instant, event_wake: bool) -> bool {
        if !event_wake && !self.poll_due(now) {
            return false;
        }
        self.next_poll = now + POLL_INTERVAL;
        self.read_new_commands();
        true
    }

    /// With a full queue this still reads ahead for lines that are not input.
    fn read_new_commands(&mut self) {
        let Some(mut source) = self.source.take() else {
            return;
        };
        // The lock and the path check guard a read; an idle poll has nothing
        // to read. vCPU0 runs this poll, and the lookup alone costs ~70 µs
        // right after guest code ran on that core.
        if source.pinned_len() != Some(self.offset) {
            let _ = source.try_with_exclusive(|file| self.read_new_commands_locked(file));
        } else {
            source.writer_busy = false;
        }
        self.source = Some(source);
    }

    fn push_line(&mut self, line: &str) {
        if line.is_empty() || line.len() > MAX_COMMAND_BYTES {
            return;
        }
        let Some(command) = LiveInputCommand::parse(line) else {
            return;
        };
        if command.is_pointer_move()
            && self
                .pending
                .back()
                .is_some_and(LiveInputCommand::is_pointer_move)
        {
            self.pending.pop_back();
            self.pending.push_back(command);
            return;
        }
        if self.pending.len() >= MAX_PENDING_COMMANDS {
            if command.is_pointer_move() {
                eprintln!("live input rejected: queue_full kind=pointer_move");
                return;
            }
            if let Some(index) = self
                .pending
                .iter()
                .position(LiveInputCommand::is_pointer_move)
            {
                self.pending.remove(index);
            } else {
                eprintln!("live input rejected: queue_full kind=critical");
                return;
            }
        }
        self.pending.push_back(command);
    }
}

#[cfg(test)]
#[path = "live_input_clock_tests/mod.rs"]
mod clock_tests;
#[cfg(test)]
mod tests {
    use super::{InputControlFile, LiveInputCommand, LiveInputController, COMPACT_AFTER_BYTES};
    use std::fs::{self, OpenOptions};
    use std::io::Write;
    use std::path::PathBuf;
    use std::time::Instant;

    fn controller() -> LiveInputController {
        LiveInputController::without_file()
    }

    #[test]
    fn key_diagnostics_redact_payloads_for_all_debug_formats() {
        for value in [
            "text:private-input",
            "text-hex:736563726574",
            "a",
            "ctrl+v",
            "text:line\nbreak",
            "malformed-private-input",
        ] {
            let command = LiveInputCommand::Key(value.into());
            assert_eq!(format!("{command:?}"), "Key(<redacted>)");
            assert_eq!(format!("{command:#?}"), "Key(<redacted>)");
        }
    }

    #[test]
    fn gamepad_updates_are_whole_reports_with_bounded_axes() {
        let mut input = controller();
        input.push_line("GAMEPAD 1 8 16384 0 0 32767 16384 512");
        input.push_line("GAMEPAD 1 8 16384 0 0 32768 16384 512");
        input.push_line("GAMEPAD 1 8 16384 0 0 32767 16384");
        let sample = super::GamepadReport::new(1, 8, [16384, 0, 0, 32767, 16384, 512]).unwrap();
        assert!(matches!(input.pending.pop_front(), Some(LiveInputCommand::Gamepad(p)) if p == sample));
        assert!(input.pending.is_empty());
    }

    #[test]
    fn live_input_accepts_only_bounded_typed_commands() {
        let mut input = controller();
        input.source = Some(InputControlFile::from_path(PathBuf::from("input.ctl")));
        input.push_line("KEY text:abc123");
        input.push_line("POINTER click:100x200");
        input.push_line("UNKNOWN anything");
        assert_eq!(input.pending.len(), 2);
        assert!(matches!(input.pending[0], LiveInputCommand::Key(_)));
        assert!(matches!(input.pending[1], LiveInputCommand::Pointer(_)));
    }

    #[test]
    fn live_input_queues_one_power_button_press_per_line() {
        let mut input = controller();
        input.push_line("POWERBUTTON");
        input.push_line("POWERBUTTON now");
        assert_eq!(input.pending.len(), 1);
        assert!(matches!(input.pending[0], LiveInputCommand::PowerButton(false)));

        let mut platform = bridgevm_hvf::platform_virt::VirtPlatform::new(Default::default());
        let mut mem = bridgevm_hvf::platform_virt::FlatGuestRam::new(0x4000_0000, 0);
        input.apply_pending(&mut platform, &mut mem, Instant::now());
        assert!(input.pending.is_empty());
        assert_eq!(platform.take_pending_spi_levels(), [(41, true)]);
    }

    #[test]
    fn power_button_does_not_wait_behind_input_the_guest_is_not_reading() {
        use bridgevm_hvf::platform_virt::{
            FlatGuestRam, VirtPlatform, VirtPlatformConfig, VirtPlatformDeviceConfig,
        };
        // Without xHCI every KEY is Busy, so it stays at the queue front.
        let mut platform = VirtPlatform::new_with_config(VirtPlatformConfig {
            fdt: Default::default(),
            devices: VirtPlatformDeviceConfig {
                xhci_present: false,
                ..Default::default()
            },
        });
        let mut mem = FlatGuestRam::new(0x4000_0000, 0);
        let mut input = controller();
        input.push_line("KEY enter");
        input.push_line("POWERBUTTON");
        input.apply_pending(&mut platform, &mut mem, Instant::now());
        input.apply_pending(&mut platform, &mut mem, Instant::now());

        assert_eq!(platform.take_pending_spi_levels(), [(41, true)]);
        assert_eq!(input.pending.len(), 1);
        assert!(matches!(input.pending[0], LiveInputCommand::Key(_)));
    }

    #[test]
    fn power_button_is_read_past_a_full_queue_and_pressed_once() {
        use bridgevm_hvf::platform_virt::{
            FlatGuestRam, VirtPlatform, VirtPlatformConfig, VirtPlatformDeviceConfig,
        };
        let path = std::env::temp_dir().join(format!(
            "bridgevm-live-input-power-{}-{}.ctl",
            std::process::id(),
            Instant::now().elapsed().as_nanos()
        ));
        // The guest reads no HID (xHCI off), so 64 clicks fill the queue first.
        let mut contents = String::new();
        for index in 0..super::MAX_PENDING_COMMANDS {
            contents.push_str(&format!("POINTER click:{index}x1\n"));
        }
        contents.push_str("POWERBUTTON\n");
        fs::write(&path, contents).unwrap();
        let mut platform = VirtPlatform::new_with_config(VirtPlatformConfig {
            fdt: Default::default(),
            devices: VirtPlatformDeviceConfig {
                xhci_present: false,
                ..Default::default()
            },
        });
        let mut mem = FlatGuestRam::new(0x4000_0000, 0);
        let mut input = controller();
        input.source = Some(InputControlFile::from_path(path.clone()));

        input.read_new_commands();
        input.apply_pending(&mut platform, &mut mem, Instant::now());
        assert_eq!(platform.take_pending_spi_levels(), [(41, true)]);

        // When the queue moves again, the reader skips the line it already pressed.
        input.pending.clear();
        input.read_new_commands();
        input.apply_pending(&mut platform, &mut mem, Instant::now());
        assert!(platform.take_pending_spi_levels().is_empty());
        assert!(input.pending.is_empty());
        fs::remove_file(path).unwrap();
    }

    /// The app's Reset: one exact `RESET` line ends the boot once, and input
    /// queued before it does not reach the guest first.
    #[test]
    fn reset_line_is_taken_once_ahead_of_queued_input() {
        let mut platform = bridgevm_hvf::platform_virt::VirtPlatform::new(Default::default());
        let mut mem = bridgevm_hvf::platform_virt::FlatGuestRam::new(0x4000_0000, 0);
        let mut input = controller();
        input.push_line("POINTER click:1x1");
        input.push_line("RESET now");
        input.push_line("RESET");
        input.apply_pending(&mut platform, &mut mem, Instant::now());
        assert_eq!(input.pending.len(), 2, "the click waits behind the reset");

        assert!(input.take_host_reset());
        assert!(!input.take_host_reset());
        assert_eq!(input.pending.len(), 1);
        assert!(matches!(input.pending[0], LiveInputCommand::Pointer(_)));
    }

    #[test]
    fn a_power_off_restarts_only_soon_after_a_press_that_asked_for_it() {
        let mut platform = bridgevm_hvf::platform_virt::VirtPlatform::new(Default::default());
        let mut mem = bridgevm_hvf::platform_virt::FlatGuestRam::new(0x4000_0000, 0);
        let now = Instant::now();
        let mut input = controller();
        let mut press = |line: &str| {
            input.push_line(line);
            input.apply_pending(&mut platform, &mut mem, now);
            input.restart_pressed
        };
        assert_eq!(press("POWERBUTTON"), None);
        assert_eq!(press("POWERBUTTON restart"), Some(now));
        assert_eq!(press("POWERBUTTON"), None, "Shut Down after Restart");
        press("POWERBUTTON restart");
        assert!(input.restarts(now + std::time::Duration::from_secs(100)));
        assert!(!input.restarts(now + std::time::Duration::from_secs(200)), "the user kept Linux running");
    }

    #[test]
    fn a_press_during_linuxs_start_arrives_once_when_linux_listens() {
        let mut platform = bridgevm_hvf::platform_virt::VirtPlatform::new(Default::default());
        let mut mem = bridgevm_hvf::platform_virt::FlatGuestRam::new(0x4000_0000, 0);
        let boot = Instant::now();
        let mut input = controller();
        input.linux_starts(boot);
        let mut at = |input: &mut LiveInputController, seconds| {
            let now = boot + std::time::Duration::from_secs(seconds);
            input.apply_pending(&mut platform, &mut mem, now);
            platform.take_pending_spi_levels()
        };
        input.push_line("POWERBUTTON restart");
        assert_eq!(at(&mut input, 5), []);
        input.push_line("POWERBUTTON");
        assert_eq!(at(&mut input, 6), []);
        let due = input.power_button_due().unwrap();
        assert_eq!(at(&mut input, (due - boot).as_secs()), [(41, true)]);
        assert!(input.restart_pressed.is_none(), "Shut Down came last");
        assert_eq!((at(&mut input, 60), input.power_button_due()), (vec![], None));
        input.linux_starts(boot);
        input.push_line("POWERBUTTON");
        assert_eq!(at(&mut input, 8), []);
        input.linux_answers(boot + std::time::Duration::from_secs(9));
        input.linux_answers(boot + std::time::Duration::from_secs(10));
        assert_eq!(at(&mut input, 13), []);
        assert!(!at(&mut input, 14).is_empty(), "sooner once the agent answers");
        input.push_line("POWERBUTTON");
        assert!(!at(&mut input, 61).is_empty(), "at once from then on");
    }

    /// PAUSE and RESUME are exact lines; the last one read wins, and queued
    /// input waits behind them for the run loop.
    #[test]
    fn pause_and_resume_lines_are_taken_by_the_run_loop() {
        let mut platform = bridgevm_hvf::platform_virt::VirtPlatform::new(Default::default());
        let mut mem = bridgevm_hvf::platform_virt::FlatGuestRam::new(0x4000_0000, 0);
        let mut input = controller();
        input.push_line("PAUSE now");
        input.push_line("POINTER click:1x1");
        input.push_line("PAUSE");
        input.apply_pending(&mut platform, &mut mem, Instant::now());
        assert_eq!(input.pending.len(), 2, "the click waits");
        assert_eq!(input.take_host_pause(), Some(true));
        assert_eq!(input.take_host_pause(), None);

        input.push_line("RESUME");
        input.push_line("PAUSE");
        input.push_line("RESUME");
        assert_eq!(input.take_host_pause(), Some(false));
        assert_eq!(input.pending.len(), 1);
        assert!(matches!(input.pending[0], LiveInputCommand::Pointer(_)));
    }

    /// A hung guest reads no HID, which is when Reset is needed most, and
    /// RESUME must reach a paused VM behind a full queue of input.
    #[test]
    fn reset_and_resume_are_read_past_a_full_queue_and_taken_once() {
        let path = std::env::temp_dir().join(format!(
            "bridgevm-live-input-reset-{}-{}.ctl",
            std::process::id(),
            Instant::now().elapsed().as_nanos()
        ));
        let mut contents = String::new();
        for index in 0..super::MAX_PENDING_COMMANDS {
            contents.push_str(&format!("POINTER click:{index}x1\n"));
        }
        contents.push_str("RESUME\nRESET\n");
        fs::write(&path, contents).unwrap();
        let mut input = controller();
        input.source = Some(InputControlFile::from_path(path.clone()));

        input.read_new_commands();
        assert_eq!(input.take_host_pause(), Some(false));
        assert!(input.take_host_reset());

        // When the queue moves again, the reader skips the line it already took.
        input.pending.clear();
        input.read_new_commands();
        assert!(!input.take_host_reset());
        assert_eq!(input.take_host_pause(), None);
        assert!(input.pending.is_empty());
        fs::remove_file(path).unwrap();
    }

    #[test]
    fn live_input_coalesces_adjacent_pointer_moves() {
        let mut input = controller();
        input.push_line("POINTER move:1x2");
        input.push_line("POINTER move:3x4");

        assert_eq!(input.pending.len(), 1);
        assert!(matches!(
            &input.pending[0],
            LiveInputCommand::Pointer(value) if value == "move:3x4"
        ));
    }

    #[test]
    fn live_input_evicts_move_to_preserve_critical_input_when_full() {
        let mut input = controller();
        input.push_line("POINTER move:1x2");
        for index in 1..64 {
            input.push_line(&format!("KEY text:critical-{index}"));
        }
        assert_eq!(input.pending.len(), 64);

        input.push_line("POINTER release:10x20");

        assert_eq!(input.pending.len(), 64);
        assert!(!input.pending.iter().any(LiveInputCommand::is_pointer_move));
        assert!(matches!(
            input.pending.back(),
            Some(LiveInputCommand::Pointer(value)) if value == "release:10x20"
        ));
    }

    #[test]
    fn live_input_parses_resize_command_and_rejects_malformed() {
        let mut input = controller();
        input.push_line("RESIZE 1920x1080");
        assert!(matches!(
            input.pending.back(),
            Some(LiveInputCommand::Resize {
                width: 1920,
                height: 1080,
                scale: None
            })
        ));
        let before = input.pending.len();
        input.push_line("RESIZE not-a-size");
        input.push_line("RESIZE 1920");
        assert_eq!(input.pending.len(), before, "malformed resizes are dropped");
    }

    #[test]
    fn live_input_takes_a_resize_scale_only_from_the_windows_ladder() {
        let mut input = controller();
        input.push_line("RESIZE 3456x2234@200");
        assert!(matches!(
            input.pending.back(),
            Some(LiveInputCommand::Resize {
                width: 3456,
                height: 2234,
                scale: Some(200)
            })
        ));
        for percent in [100, 125, 150, 175, 200, 225, 250, 300, 350, 400, 450, 500] {
            input.pending.clear();
            input.push_line(&format!("RESIZE 1280x800@{percent}"));
            assert!(
                matches!(
                    input.pending.back(),
                    Some(LiveInputCommand::Resize { scale: Some(p), .. }) if *p == percent
                ),
                "@{percent}"
            );
        }
        input.pending.clear();
        for line in [
            "RESIZE 1280x800@0",
            "RESIZE 1280x800@99",
            "RESIZE 1280x800@120",
            "RESIZE 1280x800@201",
            "RESIZE 1280x800@275",
            "RESIZE 1280x800@550",
            "RESIZE 1280x800@-200",
            "RESIZE 1280x800@",
            "RESIZE 1280x800@2x",
            "RESIZE 1280x800@200@200",
            "RESIZE @200",
        ] {
            input.push_line(line);
            assert!(input.pending.is_empty(), "{line} accepted");
        }
    }

    #[test]
    fn live_input_accepts_a_bounded_snapshot_label_and_rejects_an_empty_one() {
        let mut input = controller();

        input.push_line("SNAPSHOT ppi-uac");
        assert!(matches!(
            input.pending.back(),
            Some(LiveInputCommand::Snapshot(label)) if label == "ppi-uac"
        ));

        let before = input.pending.len();
        input.push_line("SNAPSHOT ");
        assert_eq!(input.pending.len(), before, "empty labels are dropped");
    }

    #[test]
    fn live_input_compacts_fully_consumed_large_control_file() {
        let path = std::env::temp_dir().join(format!(
            "bridgevm-live-input-{}-{}.ctl",
            std::process::id(),
            Instant::now().elapsed().as_nanos()
        ));
        let mut contents = b"POINTER click:1x2\n".to_vec();
        contents.resize(COMPACT_AFTER_BYTES as usize + 1, b'x');
        contents.push(b'\n');
        fs::write(&path, contents).unwrap();
        let mut input = controller();
        input.source = Some(InputControlFile::from_path(path.clone()));

        input.read_new_commands();
        assert_eq!(input.offset, COMPACT_AFTER_BYTES);
        assert!(fs::metadata(&path).unwrap().len() > 0);
        input.read_new_commands();

        assert_eq!(fs::metadata(&path).unwrap().len(), 0);
        assert_eq!(input.offset, 0);
        assert_eq!(input.pending.len(), 1);
        fs::remove_file(path).unwrap();
    }

    #[test]
    fn live_input_reuse_does_not_replay_commands_after_guest_reset() {
        let path = std::env::temp_dir().join(format!(
            "bridgevm-live-input-reuse-{}-{}.ctl",
            std::process::id(),
            Instant::now().elapsed().as_nanos()
        ));
        fs::write(&path, b"KEY text:first\n").unwrap();
        let mut input = controller();
        input.source = Some(InputControlFile::from_path(path.clone()));

        input.read_new_commands();
        assert_eq!(input.pending.len(), 1);
        input.pending.clear();

        OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap()
            .write_all(b"KEY text:second\n")
            .unwrap();
        input.read_new_commands();

        assert_eq!(input.pending.len(), 1);
        assert!(matches!(
            input.pending.front(),
            Some(LiveInputCommand::Key(value)) if value == "text:second"
        ));
        fs::remove_file(path).unwrap();
    }
}
