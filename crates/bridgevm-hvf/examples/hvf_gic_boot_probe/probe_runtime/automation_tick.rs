//! Automation device work under short platform guards. The agent console's
//! host work runs on its own thread; vCPU0 only exchanges its bytes here
//! (agent_console/service_thread.rs).

use super::{BootGeneration, Probe};
use crate::*;

impl BootGeneration {
    /// One automation pass on vCPU0: host input and the agent console's
    /// bytes under one hold; then scripted input, framebuffer checkpoints and the display export under
    /// another. Returns the stop the pass decided, if any.
    pub(super) unsafe fn automation_tick(
        &mut self,
        probe: &mut Probe<'_>,
        input_wake: bool,
    ) -> Option<String> {
        let automation = &mut self.automation;
        let live_input = &mut probe.services.live_input;
        automation.gate.note_checked();
        // The input file is read without the platform lock.
        let input_prepared = live_input.prepare_tick(Instant::now(), input_wake);
        let needs_video;
        let panicked = {
            let mut platform_guard = lock_platform(probe.platform, HoldSite::Automation);
            let locked_platform = &mut *platform_guard;
            needs_video = automation.camera.is_some() && locked_platform.camera_needs_frame();
            if input_prepared {
                live_input.apply_pending(
                    locked_platform,
                    probe.guest_ram,
                    std::time::Instant::now(),
                );
            }
            if let Some(line) = automation
                .no_bootable_disk
                .line(locked_platform.uart_output())
            {
                println!("{line}");
            }
            if serial_reached_linux_panic(
                locked_platform.uart_output(),
                &mut automation.serial_stop_scans,
            ) {
                true
            } else {
                for service in [&mut automation.agent_console, &mut automation.clipboard]
                    .into_iter()
                    .flatten()
                {
                    service.exchange(locked_platform, probe.guest_ram);
                }
                false
            }
        };
        if panicked {
            return Some("serial reached Linux kernel panic".into());
        }
        // Poll the local socket outside the lock, only on a guest USB read.
        let camera = automation.camera.as_mut().filter(|_| needs_video);
        let video = camera.and_then(|camera| camera.frame(Instant::now()));
        let mut platform_guard = lock_platform(probe.platform, HoldSite::Automation);
        let locked_platform = &mut *platform_guard;
        if let Some(pixels) = video {
            locked_platform.camera_frame(probe.guest_ram, pixels);
        }
        if let Some(camera) = automation.camera.as_ref().filter(|_| needs_video) {
            probe.services.input_control_wake.wake_by(camera.next());
        }
        let mut captures = Vec::new();
        if let Some(script) = &mut automation.scripted_input {
            let now = std::time::Instant::now();
            if let Some(due) = script.tick(locked_platform, probe.guest_ram, now, &mut captures) {
                automation
                    .pointer_deadline_wake
                    .arm_at(due, &mut automation.setup_input_host_wake);
            }
        }
        probe.services.input_control_wake.schedule_pointer(
            locked_platform,
            probe.guest_ram,
            std::time::Instant::now(),
        );
        // Framebuffer checkpoints read and write the frame after the lock
        // is released (display_checkpoints.rs).
        let checkpoints = crate::display_checkpoints::DisplayCheckpoints::take(
            captures,
            locked_platform,
            &mut automation.ramfb_sample_loop,
        );
        automation
            .live_display_exporter
            .export_due(locked_platform, std::time::Instant::now());
        if let Some(due) = live_input.power_button_due() {
            let now = std::time::Instant::now();
            if crate::agent_console::LINUX_ANSWERED.load(std::sync::atomic::Ordering::Relaxed) {
                live_input.linux_answers(now);
            }
            // Look for that answer every second.
            let next = due.min(now + std::time::Duration::from_secs(1));
            probe.services.input_control_wake.wake_by(next);
        }
        // On every tick: scripted input above also queues keys.
        let followup = live_input.followup(locked_platform);
        let (serial, scans) = (
            locked_platform.uart_output(),
            &mut automation.serial_stop_scans,
        );
        let stop = if probe.config.stop_on_linux && serial_reached_linux_early_boot(serial, scans) {
            Some("serial reached Linux early boot")
        } else if serial_reached_shell(serial, scans) {
            Some("serial reached UEFI shell")
        } else {
            None
        };
        checkpoints.emit_after(
            platform_guard,
            &*probe.guest_ram,
            ramfb_dump::print_checkpoint,
        );
        let wake = &mut probe.services.input_control_wake;
        let now = Instant::now();
        wake.schedule_followup(followup, now);
        // Even at latency tier 0 a throttled VMM saw 125 ms gaps in
        // Windows' 2D stream. Give vCPU0 a wake just past the desktop's
        // 15.625 ms timer. The shared timer keeps earlier input deadlines.
        if probe.config.platform_cfg.devices.virtio_gpu_present
            && !probe.config.virtio_gpu_3d
            && !probe.config.qemu_guest_agent
            && bridgevm_hvf::display_fb::activity::streaming()
        {
            wake.wake_by(now + Duration::from_secs(1) / 60);
        }
        stop.map(Into::into)
    }
}
