//! vCPU0's run loop and exit dispatch for one boot. An exit either stops
//! the boot, goes straight back to HVF or passes through automation.

#[path = "automation_tick.rs"]
mod automation_tick;
#[cfg(test)]
#[path = "automation_tick_tests.rs"]
mod automation_tick_tests;

use super::{psci_stop_reason, BootGeneration, Probe, ProbeServices};
use crate::*;

/// Where vCPU0's exit loop goes after an exit it handled; the `Err` of a
/// handler's result is the reason this boot stops.
enum AfterExit {
    /// Straight back into hv_vcpu_run.
    RunAgain,
    /// On through the exit cap and the automation pass.
    Automation,
}

/// vCPU0's exit loop. Each pass runs the pre-run work, one hv_vcpu_run and
/// the handler for its exit class, then the exit cap and the automation pass.
impl BootGeneration {
    /// Runs the guest on vCPU0 until this boot stops, and says why.
    pub(super) unsafe fn run_cpu0(&mut self, probe: &mut Probe<'_>) -> String {
        loop {
            if let Err(stop_reason) = self.cpu0_pass(probe) {
                return stop_reason;
            }
        }
    }

    #[inline]
    unsafe fn cpu0_pass(&mut self, probe: &mut Probe<'_>) -> Result<(), String> {
        self.before_run(probe)?;
        let reason = self.run_vcpu0(probe)?;
        let (automation_tick_canceled, input_wake) = self.wake_cancels(probe.services, reason);
        if let AfterExit::RunAgain = self.on_exit(probe, reason, automation_tick_canceled)? {
            return Ok(());
        }
        let max_exits = probe.config.max_exits;
        if self.exits >= max_exits {
            return Err(format!("exit cap {max_exits}"));
        }
        self.after_exit(probe, automation_tick_canceled, input_wake)
    }

    /// Before each hv_vcpu_run: a requested pause, the vTimer offset a
    /// resume left, and the pre-run interrupt drain.
    #[inline]
    unsafe fn before_run(&mut self, probe: &mut Probe<'_>) -> Result<(), String> {
        let vcpu = probe.vcpu;
        self.pause_if_requested(probe)?;
        if std::mem::take(&mut self.suspend_requested) {
            self.suspend(probe)?;
        }
        if let Some(directory) = self.save_requested.take() {
            self.save_running(probe, &directory);
        }
        crate::vcpu_latency::before_run();
        // After a resume vCPU0 takes the shifted vTimer offset on its
        // own thread, outside hv_vcpu_run (pause_gate.rs).
        crate::pause_gate::GATE.take_offset(&mut self.cpu0_offset_version, |offset| {
            crate::pause_gate::set_vtimer_offset(vcpu, offset)
        });
        // CPU0 always drains here. A renderer worker can finish an
        // asynchronous present after the post-MMIO drain but before
        // this pre-run site; treating the two drains as duplicates can
        // strand the newest frame until the guest exits again.
        let prepared = {
            let mut platform = lock_platform(probe.platform, HoldSite::PreRun);
            if let Some(bridge) = probe.services.kd_serial_bridge.as_mut() {
                bridge.pump(&mut platform);
            }
            self.drain.prepare(&mut platform, probe.guest_ram)
        };
        let delivered = prepared.and_then(|()| self.drain.finish());
        *probe.fatal_vcpu_run_error |= delivered.is_err();
        delivered
    }

    /// An input.ctl PAUSE read at the end of the last pass, or guest disk
    /// writes held for a full Mac disk (nvme disk_full.rs), pause the VM here
    /// until it resumes; an input.ctl RESET while paused ends the boot.
    unsafe fn pause_if_requested(&mut self, probe: &mut Probe<'_>) -> Result<(), String> {
        let host_stop = probe.supervision.host_stop(&self.watchdog_fired);
        // Not while a host stop is pending: the held writes stay held,
        // and vCPU0 runs on to the cancel exit that ends the run.
        let disk_full = (probe.services.nvme_storage_full.load(Ordering::Acquire)
            && host_stop.reason().is_none())
        .then(|| {
            lock_platform(
                probe.platform,
                HoldSite::Automation,
            )
            .nvme_disk_full()
        })
        .flatten();
        if !(std::mem::take(&mut self.pause_requested) || disk_full.is_some()) {
            return Ok(());
        }
        if let Some(full) = &disk_full {
            crate::pause_gate::report_storage_full(full);
        }
        // No HDA DMA or MSI while paused; with no PCM written, the
        // CoreAudio supervisor pauses the AudioQueue (IDLE_PAUSE).
        let hda_quiesced = probe.hda_service_tick.quiesce();
        let paused = crate::pause_gate::pause_and_wait(
            &mut probe.services.live_input,
            self.secondary_vcpus.as_ref(),
            || host_stop.reason().is_some(),
            // The held writes complete before any vCPU runs.
            || {
                lock_platform(
                    probe.platform,
                    HoldSite::Automation,
                )
                .retry_nvme_held(probe.guest_ram)
            },
        );
        drop(hda_quiesced);
        match paused {
            crate::pause_gate::PausedExit::Reset => Err(self.host_reset()),
            crate::pause_gate::PausedExit::Suspend => {
                self.suspend_requested = true;
                Ok(())
            }
            // Windows' wall clock fell behind by the pause, as after
            // a host sleep: the agent puts it back on host time.
            crate::pause_gate::PausedExit::Resumed(paused) => {
                if let Some(agent) = self.automation.agent_console.as_mut() {
                    agent.note_vm_pause(paused);
                }
                Ok(())
            }
        }
    }

    /// An input.ctl SUSPEND: save the VM and end the run (`Err`), or say why
    /// not and run on.
    unsafe fn suspend(&mut self, probe: &mut Probe<'_>) -> Result<(), String> {
        let started = Instant::now();
        // No device thread moves the guest's state while it is saved.
        let hda_quiesced = probe.hda_service_tick.quiesce();
        let gpu_quiesced = probe.gpu_queue.quiesce();
        let secondaries = self.secondary_vcpus.as_ref();
        if !crate::pause_gate::stop_vcpus(secondaries) {
            println!("BVSUSPEND failed: a vCPU did not stop");
            return Ok(());
        }
        println!("BVSUSPEND saving");
        let saved = probe.config.suspend_state.clone()
            .ok_or_else(|| std::io::Error::other("this VM has no suspend file"))
            .and_then(|path| self.save_stopped(probe, &path).map(|()| path));
        match saved {
            Ok(path) => {
                println!(
                    "BVSUSPEND saved ms={} path={}",
                    started.elapsed().as_millis(),
                    path.display()
                );
                // The secondaries stay at the gate until the stop ends them.
                Err("suspended to disk".into())
            }
            Err(error) => {
                println!("BVSUSPEND failed: {error}");
                drop((hda_quiesced, gpu_quiesced));
                let paused = crate::pause_gate::run_vcpus(started);
                if let Some(agent) = self.automation.agent_console.as_mut() {
                    agent.note_vm_pause(paused);
                }
                Ok(())
            }
        }
    }

    /// An input.ctl SAVE: the state of the running VM, with copies of its
    /// disk and UEFI variables, into `directory`; then the VM runs on.
    unsafe fn save_running(&mut self, probe: &mut Probe<'_>, directory: &Path) {
        let started = Instant::now();
        let hda_quiesced = probe.hda_service_tick.quiesce();
        let gpu_quiesced = probe.gpu_queue.quiesce();
        if !crate::pause_gate::stop_vcpus(self.secondary_vcpus.as_ref()) {
            println!("BVSAVE failed: a vCPU did not stop");
            return;
        }
        let saved = crate::suspend::copy_disks(&probe.config.media, directory, || {
            self.save_stopped(probe, &directory.join("suspend.state"))
        });
        drop((hda_quiesced, gpu_quiesced));
        let paused = crate::pause_gate::run_vcpus(started);
        if let Some(agent) = self.automation.agent_console.as_mut() {
            agent.note_vm_pause(paused);
        }
        match saved {
            Ok(()) => println!(
                "BVSAVE saved ms={} path={}",
                started.elapsed().as_millis(),
                directory.display()
            ),
            Err(error) => println!("BVSAVE failed: {error}"),
        }
    }

    /// Every vCPU is stopped: write the VM's state to `path`.
    unsafe fn save_stopped(&self, probe: &mut Probe<'_>, path: &Path) -> std::io::Result<()> {
        let controls = self
            .secondary_vcpus
            .as_ref()
            .map_or(&[][..], |set| set.shared.controls.as_slice());
        let off = |control: &VcpuControl| {
            *control.state.lock().expect("secondary vCPU state mutex") == PsciState::Off
        };
        let captured = crate::pause_gate::GATE.collect(|captured| {
            controls
                .iter()
                .all(|control| off(control) || captured.iter().any(|(index, _)| *index == control.index))
        })?;
        let mut secondaries: Vec<_> = controls.iter().map(|_| None).collect();
        for (index, registers) in captured {
            secondaries[index as usize - 1] = Some(registers?);
        }
        let guest_count = crate::pause_gate::GATE
            .paused_count()
            .ok_or_else(|| std::io::Error::other("the VM is not stopped"))?;
        let mut platform = lock_platform(
            probe.platform,
            HoldSite::Automation,
        );
        crate::suspend::save(
            path,
            probe.config,
            probe.vcpu,
            crate::suspend::StoppedCpus {
                secondaries,
                guest_count,
            },
            probe.media_lease,
            &mut platform,
            probe.guest_ram,
        )
    }

    /// The app's Reset: end this boot exactly as the guest's PSCI
    /// SYSTEM_RESET does, so the runtime recreates the helper.
    fn host_reset(&mut self) -> String {
        self.terminal = Some(PsciTerminalAction::SystemReset);
        "host reset (input.ctl RESET)".into()
    }

    /// One hv_vcpu_run, counted; a terminal PSCI call a secondary forwarded
    /// stops the boot here.
    #[inline]
    unsafe fn run_vcpu0(&mut self, probe: &mut Probe<'_>) -> Result<u32, String> {
        let status = hv_vcpu_run(probe.vcpu);
        let secondaries = self.secondary_vcpus.as_ref();
        let error = if status != 0 {
            Some(format!("hv_vcpu_run error {status:#x}"))
        } else {
            // A failing secondary wakes vCPU0, or cancels its next run.
            secondaries
                .and_then(SecondaryVcpuSet::failed_cpu)
                .map(|index| format!("secondary vCPU{index} fatal run error"))
        };
        if let Some(error) = error {
            *probe.fatal_vcpu_run_error = true;
            return Err(error);
        }
        self.exits += 1;
        if let Some(&action) = secondaries.and_then(|set| set.shared.terminal.get()) {
            return Err(self.psci_stop(probe, action));
        }
        Ok((*probe.exit).reason)
    }

    /// The stop for a guest SYSTEM_OFF or SYSTEM_RESET, from any vCPU.
    fn psci_stop(&mut self, probe: &Probe<'_>, mut action: PsciTerminalAction) -> String {
        if action == PsciTerminalAction::SystemOff && probe.services.live_input.restarts(Instant::now()) {
            action = PsciTerminalAction::SystemReset;
        }
        self.terminal = Some(action);
        psci_stop_reason(action)
    }

    /// Which host wakes this exit answers, each wake's fired flag consumed
    /// in this order. Returns whether an automation wake merged into the exit, and whether the
    /// input-control wake was one of them.
    #[inline]
    fn wake_cancels(&mut self, services: &ProbeServices, reason: u32) -> (bool, bool) {
        let watchdog_fired = &self.watchdog_fired;
        let automation = &self.automation;
        let setup_input_wake_canceled = automation
            .setup_input_host_wake
            .canceled_by_host_wake(reason, watchdog_fired);
        let service_wake_canceled = services
            .agent_service_wake
            .canceled_by_service_wake(reason, watchdog_fired);
        let input_wake = services.input_control_wake.canceled(reason, watchdog_fired);
        let setup_input_wake_canceled = setup_input_wake_canceled || input_wake;
        let vblank_wake_canceled = services
            .gpu_vblank_wake
            .canceled_by_vblank_wake(reason, watchdog_fired);
        let automation_tick_canceled = setup_input_wake_canceled
            || service_wake_canceled
            || vblank_wake_canceled;
        (automation_tick_canceled, input_wake)
    }

    /// One exit by class, unless an automation wake merged into it.
    #[inline]
    unsafe fn on_exit(
        &mut self,
        probe: &mut Probe<'_>,
        reason: u32,
        automation_tick_canceled: bool,
    ) -> Result<AfterExit, String> {
        let vcpu = probe.vcpu;
        if reason == EXIT_CANCELED {
            // Check terminal flags even when an automation wake merged
            // into this cancel: a host diagnostic request must not be
            // mistaken for a service tick.
            if let Some(reason) = probe.supervision.host_stop(&self.watchdog_fired).reason() {
                return Err(reason.into());
            }
            if !automation_tick_canceled {
                return Ok(AfterExit::RunAgain);
            }
        }
        if automation_tick_canceled {
            return Ok(AfterExit::Automation);
        }
        match reason {
            // The in-kernel GIC owns the vtimer and delivers PPI 27 with no
            // userspace exit. Never "recover" it by unmasking it or rewriting
            // CNTV_CVAL on canceled exits: that kept the PPI from going
            // pending, and UEFI parked in its boot countdown.
            EXIT_VTIMER => {
                hv_vcpu_set_vtimer_mask(vcpu, true);
                let max_exits = probe.config.max_exits;
                if self.exits >= max_exits {
                    return Err(format!("exit cap {max_exits}"));
                }
                Ok(AfterExit::RunAgain)
            }
            EXIT_EXCEPTION => self.on_exception(probe),
            _ => {
                *probe.fatal_vcpu_run_error = true;
                Err(format!("exit reason {reason}"))
            }
        }
    }

    /// A guest exception (vcpu_exit.rs); one that cannot be handled ends the
    /// run as a failure.
    unsafe fn on_exception(&mut self, probe: &mut Probe<'_>) -> Result<AfterExit, String> {
        let controls = self.secondary_vcpus.as_ref();
        let stopped = StoppedVcpu {
            vcpu: probe.vcpu,
            exception: &(*probe.exit).exception,
            platform: probe.platform,
            guest_ram: probe.guest_ram,
            nvme_io_worker: probe.nvme_io_worker,
            drain: &mut self.drain,
            controls: controls.map_or(&[], |set| set.shared.controls.as_slice()),
        };
        let handled = stopped.handle();
        *probe.fatal_vcpu_run_error |= handled.is_err();
        match handled? {
            Handled::Retry => return Ok(AfterExit::RunAgain),
            Handled::Device { uart_write: true } => self.automation.gate.mark_serial_output_dirty(),
            Handled::Unlocked | Handled::Device { .. } => {}
            Handled::CpuOff => {
                hv_vcpu_set_reg(probe.vcpu, HV_REG_X0, PSCI_NOT_SUPPORTED);
            }
            Handled::Terminal(action) => return Err(self.psci_stop(probe, action)),
        }
        Ok(AfterExit::Automation)
    }

    /// The automation pass when one is due, then the app's Reset and Pause.
    unsafe fn after_exit(
        &mut self,
        probe: &mut Probe<'_>,
        automation_tick_canceled: bool,
        input_wake: bool,
    ) -> Result<(), String> {
        let tick = Instant::now();
        let mut host_reset = false;
        let mut host_pause = None;
        let automation_stop_reason = if self.automation.gate.should_check(
            automation_tick_canceled
                || self.automation.ramfb_sample_loop.due(tick)
                || self.automation.live_display_exporter.due(tick)
                || probe.services.live_input.poll_due(tick),
        ) {
            let reason = self.automation_tick(probe, input_wake);
            host_reset = probe.services.live_input.take_host_reset();
            host_pause = probe.services.live_input.take_host_pause();
            self.suspend_requested |= probe.services.live_input.take_host_suspend(false);
            if let Some(directory) = probe.services.live_input.take_host_save() {
                self.save_requested = Some(directory);
            }
            reason
        } else {
            None
        };
        if let Some(reason) = automation_stop_reason {
            return Err(reason);
        }
        if host_reset {
            return Err(self.host_reset());
        }
        match crate::pause_gate::request(host_pause, false) {
            // Paused at the top of the next pass, before vCPU0 runs again.
            crate::pause_gate::Request::Pause => self.pause_requested = true,
            crate::pause_gate::Request::AlreadyRunning => crate::pause_gate::answer_running(),
            _ => {}
        }
        Ok(())
    }
}
