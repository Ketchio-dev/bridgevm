//! Apply at most one prepared input command while holding the platform.

use super::key_actions::{self, KeyCommand};
use super::{LiveInputCommand, LiveInputController};
use crate::xhci_hid_input::parse_pointer_input_actions;
use bridgevm_hvf::fwcfg::GuestMemoryMut;
use bridgevm_hvf::platform_virt::VirtPlatform;
use bridgevm_hvf::xhci::{XhciPointerInputQueueError, XhciSetupInputQueueError};
use std::time::Instant;

impl LiveInputController {
    /// `now` is sampled after reacquiring the platform, independently of file I/O.
    pub fn apply_pending(
        &mut self,
        platform: &mut VirtPlatform,
        mem: &mut dyn GuestMemoryMut,
        now: Instant,
    ) {
        // A busy xHCI queue keeps the front KEY/POINTER command until the guest
        // reads its reports. The power button must not wait behind input the
        // guest is not reading (early boot, xHCI off), so it is pressed first.
        while let Some(index) = self
            .pending
            .iter()
            .position(LiveInputCommand::is_power_button)
        {
            let restart = matches!(
                self.pending.remove(index),
                Some(LiveInputCommand::PowerButton(true))
            );
            self.power_button = Some(restart);
            if self.power_button_due().is_some_and(|from| now < from) {
                println!("BVPOWER button held until Linux has started");
            }
        }
        if platform.guest_asleep() {
            self.wake_guest(platform, now);
        }
        if self.power_button_due().is_none_or(|from| now >= from) {
            if let Some(restart) = self.power_button.take() {
                self.restart_pressed = restart.then_some(now);
                press_power_button(platform);
            }
        }
        self.read_suspend();
        // A reset ends this boot and a pause stops it: the run loop takes
        // either after this tick, and queued input waits until then.
        if self.pending.iter().any(LiveInputCommand::is_run_control) {
            return;
        }
        self.order.observe(platform, now);
        self.apply_host_commands(platform, mem);
        self.apply_input(platform, mem, now);
        if self.suspend.is_some() {
            self.suspend = Some(!self.input_is_being_read(platform));
        }
    }

    /// A sleeping guest reads no input: a key press, a click or the wheel wakes it,
    /// and what was typed at the dark screen is dropped rather than typed later.
    /// Shut Down and Restart wake it too, and press the power button once it is up.
    fn wake_guest(&mut self, platform: &mut VirtPlatform, now: Instant) {
        let mut pressed = false;
        if self.power_button.is_some() {
            platform.press_wake_button();
            self.power_button_from = Some(now + std::time::Duration::from_secs(5));
        }
        self.pending.retain(|command| {
            pressed |= match command {
                LiveInputCommand::Key(value) => !value.trim_start().starts_with("up:"),
                LiveInputCommand::Pointer(value) => {
                    !command.is_plain_move() && !value.starts_with("release:")
                }
                _ => return true,
            };
            // Keep the queue receipt for the app, but distinguish it from delivery to the device.
            if command.is_pointer_move() {
                note_accepted(command, &mut self.accepted_pointer_moves);
            } else {
                println!("live input accepted: command={command:?} asleep");
            }
            false
        });
        if pressed {
            platform.press_wake_button();
            println!("BVSLEEP wake pressed");
        }
    }

    /// Queue the KEY or POINTER command whose turn it is.
    fn apply_input(
        &mut self,
        platform: &mut VirtPlatform,
        mem: &mut dyn GuestMemoryMut,
        now: Instant,
    ) {
        let Some(command) = self.pending.front() else {
            drain_linux_keyboard(platform, mem, now);
            return;
        };
        // Keep file order across the two endpoints: Shift before the press it
        // modifies, a whole text before the click that moves the focus.
        let waits = match command {
            LiveInputCommand::Key(_) => self.order.pointer_waiting(),
            _ => self.order.keyboard_waiting() && !command.is_plain_move(),
        };
        if waits {
            drain_linux_keyboard(platform, mem, now);
            return;
        }
        platform.set_host_now(now);
        match queue_input(command, platform, mem) {
            Ok(accepted) => {
                if accepted {
                    note_accepted(command, &mut self.accepted_pointer_moves);
                }
                self.pending.pop_front();
            }
            Err(true) => {
                if matches!(command, LiveInputCommand::Key(_)) {
                    drain_linux_keyboard(platform, mem, now);
                }
                self.pass_busy_endpoint(platform, mem);
            }
            Err(false) => {
                eprintln!("live input rejected: command={command:?} queue_error=invalid");
                self.pending.pop_front();
            }
        }
    }
}

impl LiveInputController {
    /// Apply the commands that are not input, wherever they are in the queue:
    /// the guest may be reading none of the input before them. Only while it
    /// does read, a resize waits for the click before it, which was aimed at
    /// the old size, and a checkpoint for everything it is to show.
    fn apply_host_commands(&mut self, platform: &mut VirtPlatform, mem: &mut dyn GuestMemoryMut) {
        let unread = self.order.unread();
        let (mut input, mut click) = (false, false);
        let mut index = 0;
        while let Some(command) = self.pending.get(index) {
            let waits = match command {
                LiveInputCommand::Key(_) | LiveInputCommand::Pointer(_) => {
                    input = true;
                    click |= matches!(command, LiveInputCommand::Pointer(_))
                        && !command.is_plain_move();
                    true
                }
                LiveInputCommand::Resize { .. } | LiveInputCommand::ResizeSecond(..) => {
                    click && !unread
                }
                LiveInputCommand::Snapshot(_) => input && !unread,
                _ => false,
            };
            if waits {
                index += 1;
            } else if let Some(command) = self.pending.remove(index) {
                apply_host_command(&command, platform, mem);
            }
        }
    }

    /// Whether a SUSPEND should wait: input is left and the guest is taking it.
    /// What it has not read when the VM is saved is dropped, not kept for the
    /// resumed Windows, which may be days later.
    fn input_is_being_read(&self, platform: &VirtPlatform) -> bool {
        if platform.pending_keyboard_reports() != 0 || platform.has_pending_pointer_reports() {
            return !self.order.unread();
        }
        !self.pending.is_empty() && platform.xhci_hid_endpoints_running().contains(&true)
    }

    fn read_suspend(&mut self) {
        let before = self.pending.len();
        self.pending.retain(|command| !command.is_suspend());
        if self.pending.len() != before {
            self.suspend = Some(false);
        }
    }

    /// The front command's endpoint is busy. The first command behind it for
    /// the other endpoint goes ahead if it is a plain move, so that typing does
    /// not freeze the mouse, or if the guest does not read the busy endpoint.
    /// Each endpoint keeps its own order, and nothing passes another command.
    fn pass_busy_endpoint(&mut self, platform: &mut VirtPlatform, mem: &mut dyn GuestMemoryMut) {
        let keyboard = matches!(self.pending.front(), Some(LiveInputCommand::Key(_)));
        let same_endpoint = |command: &LiveInputCommand| match command {
            LiveInputCommand::Key(_) => keyboard,
            LiveInputCommand::Pointer(_) => !keyboard,
            _ => false,
        };
        let Some(index) = self.pending.iter().position(|next| !same_endpoint(next)) else {
            return;
        };
        let command = &self.pending[index];
        let unread = match command {
            LiveInputCommand::Pointer(_) => !self.order.keyboard_waiting(),
            LiveInputCommand::Key(_) => !self.order.pointer_waiting(),
            _ => return,
        };
        if !(unread || command.is_plain_move()) {
            return;
        }
        match queue_input(command, platform, mem) {
            Ok(true) => note_accepted(command, &mut self.accepted_pointer_moves),
            Ok(false) => {}
            Err(_) => return, // busy, or judged once it is in front
        }
        self.pending.remove(index);
    }

    /// Linux boots from `now`. Its kernel takes a press from the first second on,
    /// but nothing acts on it until systemd-logind listens, about 10 s after the
    /// start in Fedora 45, and the kernel keeps no key for it. Slower systems
    /// need longer.
    pub fn linux_starts(&mut self, now: Instant) {
        self.power_button_from = Some(now + std::time::Duration::from_secs(30));
    }

    /// Linux's agent answers: systemd-logind starts at about the same time.
    pub fn linux_answers(&mut self, now: Instant) {
        let soon = now + std::time::Duration::from_secs(5);
        self.power_button_from = self.power_button_from.map(|from| from.min(soon));
    }

    /// When a held press is due.
    pub fn power_button_due(&self) -> Option<Instant> {
        self.power_button.and(self.power_button_from)
    }

    /// Whether a guest power-off at `now` is the restart the app asked for. A
    /// desktop may ask first for a minute, and its services take their time;
    /// after that the user kept the guest running, and a power-off is one.
    pub fn restarts(&self, now: Instant) -> bool {
        self.restart_pressed
            .is_some_and(|at| now.duration_since(at) < std::time::Duration::from_secs(180))
    }

    /// True when a RESET line was read since the last call: the run loop then
    /// ends the boot as a guest SYSTEM_RESET does, so the runtime recreates
    /// the helper.
    pub fn take_host_reset(&mut self) -> bool {
        let before = self.pending.len();
        self.pending.retain(|command| !command.is_reset());
        if self.pending.len() == before {
            return false;
        }
        let t = super::STARTED.get().map_or(0, |at| at.elapsed().as_millis());
        println!("BVPOWER host reset t={t}");
        true
    }

    /// True once for a SUSPEND line, when the guest has read the input before it
    /// or is not going to: a `paused` one reads nothing.
    pub fn take_host_suspend(&mut self, paused: bool) -> bool {
        self.read_suspend();
        self.suspend.take_if(|done| *done || paused).is_some()
    }

    /// The directory of a SAVE line read since the last call. One read while
    /// the VM is paused waits here until it runs again.
    pub fn take_host_save(&mut self) -> Option<std::path::PathBuf> {
        let mut directory = None;
        self.pending.retain(|command| match command {
            LiveInputCommand::Save(path) => {
                directory = Some(path.clone());
                false
            }
            _ => true,
        });
        directory
    }

    /// The last PAUSE (`Some(true)`) or RESUME (`Some(false)`) read since the
    /// last call, if any; the run loop pauses or resumes every vCPU.
    pub fn take_host_pause(&mut self) -> Option<bool> {
        let mut last = None;
        self.pending.retain(|command| match command {
            LiveInputCommand::Pause(paused) => {
                last = Some(*paused);
                false
            }
            _ => true,
        });
        last
    }
}

// The next pre-run drain is after followup() samples the backlog. Count a
// ready Linux report now, even if the tap already left the command FIFO.
fn drain_linux_keyboard(platform: &mut VirtPlatform, mem: &mut dyn GuestMemoryMut, now: Instant) {
    if platform.pending_keyboard_reports() != 0 && crate::env_flag("BRIDGEVM_LINUX_KEYBOARD") {
        platform.set_host_now(now);
        platform.drain_xhci_setup_input_reports(mem);
    }
}

fn apply_host_command(
    command: &LiveInputCommand,
    platform: &mut VirtPlatform,
    mem: &mut dyn GuestMemoryMut,
) {
    match command {
        LiveInputCommand::Gamepad(report) => platform.update_xhci_gamepad(mem, *report),
        LiveInputCommand::Resize {
            width,
            height,
            scale,
        } => {
            let size = (*width, *height);
            platform.request_virtio_gpu_resolution(size.0, size.1);
            // The device now reports the size (also when it already did);
            // Windows only switches when the guest agent asks it to.
            if platform.virtio_gpu_resolution() != Some(size) {
                eprintln!("live input rejected: kind=resize {width}x{height} (no-gpu/out-of-range)");
                return;
            }
            crate::agent_console::request_desktop_mode(size);
            match scale {
                // The agent sets it once the desktop has switched.
                Some(percent) => {
                    crate::agent_console::request_desktop_scale(*percent);
                    println!("live input accepted: resize={width}x{height}@{percent}");
                }
                None => println!("live input accepted: resize={width}x{height}"),
            }
        }
        LiveInputCommand::ResizeSecond(width, height) => {
            let changed = platform.request_second_display_resolution(*width, *height);
            println!("live input accepted: resize2={width}x{height} changed={changed}");
        }
        LiveInputCommand::Snapshot(label) => {
            crate::ramfb_dump::print_checkpoint_for_platform(label, platform, mem);
            println!("live input accepted: snapshot={label:?}");
        }
        LiveInputCommand::Mute(muted) => {
            if platform.set_hda_output_muted(*muted) {
                bridgevm_hvf::host_log::out(format_args!("BVAUDIO muted={}", u8::from(*muted)));
            } else {
                bridgevm_hvf::host_log::out("BVAUDIO unavailable");
            }
        }
        LiveInputCommand::Volume(percent) => {
            if platform.set_hda_output_volume(*percent) {
                bridgevm_hvf::host_log::out(format_args!("BVAUDIO volume={percent}"));
            } else {
                bridgevm_hvf::host_log::out("BVAUDIO unavailable");
            }
        }
        LiveInputCommand::Disc(path) => {
            let changed = platform.change_disc(path.as_deref(), mem);
            crate::boot_media_setup::report_disc(path.as_deref(), changed.map(drop));
        }
        LiveInputCommand::NetLink(up) => {
            let cable = if !platform.set_virtio_net_connected(*up) {
                "unavailable"
            } else if *up {
                "up"
            } else {
                "down"
            };
            println!("BVNET cable={cable}");
        }
        _ => unreachable!("input and run control are handled in apply_pending"),
    }
}

/// The app counts the accepted and rejected lines this file prints as commands
/// taken (HvfLegacyInputActivity.swift): change their wording on both sides.
///
/// Queue a KEY or POINTER command: `Ok(false)` if it was rejected, `Err(true)`
/// if its endpoint is busy.
fn queue_input(
    command: &LiveInputCommand,
    platform: &mut VirtPlatform,
    mem: &mut dyn GuestMemoryMut,
) -> Result<bool, bool> {
    match command {
        LiveInputCommand::Key(value) => match key_actions::parse_command(value) {
            Ok(KeyCommand::Tap(actions)) => platform
                .queue_xhci_setup_input_actions_with_mem(&actions, mem)
                .map(|()| true)
                .map_err(|error| matches!(error, XhciSetupInputQueueError::Busy)),
            // A press already held, or a release of a key not held, is accepted and changes nothing.
            Ok(KeyCommand::Hold { action, down }) => platform
                .queue_xhci_setup_input_hold_with_mem(action, down, mem)
                .map(|()| true)
                .map_err(|error| matches!(error, XhciSetupInputQueueError::Busy)),
            Err(error) => {
                eprintln!("live input rejected: kind=key parse_error={}", error);
                Ok(false)
            }
        },
        LiveInputCommand::Pointer(value) => match parse_pointer_input_actions(value) {
            Ok(actions) => {
                { platform.queue_xhci_pointer_input_actions_with_mem(&actions, mem) }
                    .map(|()| true)
                    .map_err(|error| matches!(error, XhciPointerInputQueueError::Busy))
            }
            Err(error) => {
                eprintln!("live input rejected: kind=pointer parse_error={error}");
                Ok(false)
            }
        },
        _ => unreachable!("only KEY and POINTER commands queue reports"),
    }
}

fn note_accepted(command: &LiveInputCommand, pointer_moves: &mut u64) {
    if !command.is_pointer_move() {
        println!("live input accepted: command={command:?}");
        return;
    }
    *pointer_moves = pointer_moves.saturating_add(1);
    if *pointer_moves % 1024 == 0 {
        println!("live input accepted: kind=pointer_move total={pointer_moves}");
    }
}

fn press_power_button(platform: &mut VirtPlatform) {
    platform.press_power_button();
    let t = super::STARTED.get().map_or(0, |at| at.elapsed().as_millis());
    println!("BVPOWER button pressed t={t}");
    use std::io::Write as _;
    let _ = std::io::stdout().flush();
}
