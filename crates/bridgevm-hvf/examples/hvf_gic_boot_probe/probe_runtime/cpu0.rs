//! vCPU0's run loop and exit dispatch for one boot. An exit either stops
//! the boot, goes straight back to HVF or passes through automation.

#[path = "automation_tick.rs"]
mod automation_tick;
#[cfg(test)]
#[path = "automation_tick_tests.rs"]
mod automation_tick_tests;

use super::{BootGeneration, Probe, Stop, StopKind};
use crate::*;
use std::io;

/// What brought vCPU0 to the automation pass.
#[derive(Clone, Copy, Eq, PartialEq)]
enum Wake {
    /// An exit the guest caused.
    Guest,
    /// A host wake: the agent's bytes, a display tick, a due report.
    Host,
    /// input.ctl changed, alone or with another host wake.
    Input,
}

/// vCPU0's exit loop; the `Err` of any step is the stop that ends this boot.
impl BootGeneration {
    /// Runs the guest on vCPU0 until this boot stops, and says why.
    pub(super) unsafe fn run_cpu0(&mut self, probe: &mut Probe<'_>) -> Stop {
        loop {
            if let Err(stop) = self.cpu0_pass(probe) {
                return stop;
            }
        }
    }

    /// The pre-run work, one hv_vcpu_run and its exit, then the automation
    /// pass unless the exit goes straight back into hv_vcpu_run.
    #[inline]
    unsafe fn cpu0_pass(&mut self, probe: &mut Probe<'_>) -> Result<(), Stop> {
        self.before_run(probe)?;
        let wake = match self.run_vcpu0(probe)? {
            EXIT_CANCELED => self.host_wake(probe)?,
            // The in-kernel GIC owns the vtimer and delivers PPI 27 with no
            // userspace exit. Never "recover" it by unmasking it or rewriting
            // CNTV_CVAL on canceled exits: that kept the PPI from going
            // pending, and UEFI parked in its boot countdown.
            EXIT_VTIMER => {
                hv_vcpu_set_vtimer_mask(probe.vcpu, true);
                None
            }
            EXIT_EXCEPTION => self.on_exception(probe)?,
            reason => return Err(Stop::failed(format!("exit reason {reason}"))),
        };
        match wake {
            Some(wake) => self.after_exit(probe, wake),
            None => Ok(()),
        }
    }

    /// Before each hv_vcpu_run: a requested pause, the vTimer offset a
    /// resume left, and the pre-run interrupt drain.
    #[inline]
    unsafe fn before_run(&mut self, probe: &mut Probe<'_>) -> Result<(), Stop> {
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
        delivered.map_err(Stop::failed)
    }

    /// An input.ctl PAUSE read at the end of the last pass, or guest disk
    /// writes held for a full Mac disk (nvme disk_full.rs), pause the VM here
    /// until it resumes; an input.ctl RESET while paused ends the boot.
    unsafe fn pause_if_requested(&mut self, probe: &mut Probe<'_>) -> Result<(), Stop> {
        let host_stop = probe.supervision.host_stop(&self.watchdog_fired);
        // Not while a host stop is pending: the held writes stay held,
        // and vCPU0 runs on to the cancel exit that ends the run.
        let disk_full = (probe.services.nvme_storage_full.load(Ordering::Acquire)
            && host_stop.reason().is_none())
        .then(|| lock_platform(probe.platform, HoldSite::Automation).nvme_disk_full())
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
            || lock_platform(probe.platform, HoldSite::Automation).retry_nvme_held(probe.guest_ram),
        );
        drop(hda_quiesced);
        match paused {
            crate::pause_gate::PausedExit::Reset => Err(host_reset()),
            crate::pause_gate::PausedExit::Suspend => {
                self.suspend_requested = true;
                Ok(())
            }
            crate::pause_gate::PausedExit::Resumed(paused) => {
                self.note_pause(paused);
                Ok(())
            }
        }
    }

    /// Windows' wall clock fell behind by `paused`, as after a host sleep:
    /// the agent puts it back on host time.
    fn note_pause(&mut self, paused: Duration) {
        if let Some(agent) = self.automation.agent_console.as_mut() {
            agent.note_vm_pause(paused);
        }
    }

    /// An input.ctl SUSPEND: save the VM and end the run (`Err`), or say why
    /// not and run on.
    unsafe fn suspend(&mut self, probe: &mut Probe<'_>) -> Result<(), Stop> {
        let saved = self.with_vm_stopped(probe, false, |boot, probe| {
            println!("BVSUSPEND saving");
            let path = probe.config.suspend_state.as_deref();
            let path = path.ok_or_else(|| io::Error::other("this VM has no suspend file"))?;
            boot.save_stopped(probe, path).map(|()| path)
        });
        match saved {
            Ok((path, ms)) => {
                println!("BVSUSPEND saved ms={ms} path={}", path.display());
                // The secondaries stay at the gate until the stop ends them.
                Err(Stop::new(StopKind::Host, "suspended to disk"))
            }
            Err(error) => {
                println!("BVSUSPEND failed: {error}");
                Ok(())
            }
        }
    }

    /// An input.ctl SAVE: the state of the running VM, with copies of its
    /// disk and UEFI variables, into `directory`; then the VM runs on.
    unsafe fn save_running(&mut self, probe: &mut Probe<'_>, directory: &Path) {
        let saved = self.with_vm_stopped(probe, true, |boot, probe| {
            let tpm = probe.config.tpm_state_dir.as_deref();
            crate::suspend::copy_disks(&probe.config.media, tpm, directory, || {
                boot.save_stopped(probe, &directory.join("suspend.state"))
            })
        });
        match saved {
            Ok(((), ms)) => println!("BVSAVE saved ms={ms} path={}", directory.display()),
            Err(error) => println!("BVSAVE failed: {error}"),
        }
    }

    /// `save` while no vCPU runs and no device thread moves the guest's state,
    /// and how many milliseconds it took. The VM runs on after a failure, and
    /// after a success too if `run_on`.
    unsafe fn with_vm_stopped<'a, T>(
        &mut self,
        probe: &mut Probe<'a>,
        run_on: bool,
        save: impl FnOnce(&Self, &mut Probe<'a>) -> io::Result<T>,
    ) -> io::Result<(T, u128)> {
        let started = Instant::now();
        let quiesced = (probe.hda_service_tick.quiesce(), probe.gpu_queue.quiesce());
        if !crate::pause_gate::stop_vcpus(self.secondary_vcpus.as_ref()) {
            return Err(io::Error::other("a vCPU did not stop"));
        }
        let saved = save(self, probe);
        drop(quiesced);
        if run_on || saved.is_err() {
            let paused = crate::pause_gate::run_vcpus(started);
            self.note_pause(paused);
        }
        saved.map(|saved| (saved, started.elapsed().as_millis()))
    }

    /// Every vCPU is stopped: write the VM's state to `path`.
    unsafe fn save_stopped(&self, probe: &mut Probe<'_>, path: &Path) -> io::Result<()> {
        let controls = self
            .secondary_vcpus
            .as_ref()
            .map_or(&[][..], |set| set.shared.controls.as_slice());
        let off = |control: &VcpuControl| {
            *control.state.lock().expect("secondary vCPU state mutex") == PsciState::Off
        };
        let captured = crate::pause_gate::GATE.collect(|captured| {
            controls.iter().all(|control| {
                off(control) || captured.iter().any(|(index, _)| *index == control.index)
            })
        })?;
        let mut secondaries: Vec<_> = controls.iter().map(|_| None).collect();
        for (index, registers) in captured {
            secondaries[index as usize - 1] = Some(registers?);
        }
        let guest_count = crate::pause_gate::GATE
            .paused_count()
            .ok_or_else(|| io::Error::other("the VM is not stopped"))?;
        let mut platform = lock_platform(probe.platform, HoldSite::Automation);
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

    /// One hv_vcpu_run, counted, and its exit reason. A secondary that failed
    /// or forwarded a terminal PSCI call stops the boot here.
    #[inline]
    unsafe fn run_vcpu0(&mut self, probe: &mut Probe<'_>) -> Result<u32, Stop> {
        let status = hv_vcpu_run(probe.vcpu);
        if status != 0 {
            return Err(Stop::failed(format!("hv_vcpu_run error {status:#x}")));
        }
        self.exits += 1;
        if let Some(secondaries) = &self.secondary_vcpus {
            // A failing secondary wakes vCPU0, or cancels its next run.
            if let Some(index) = secondaries.failed_cpu() {
                return Err(Stop::failed(format!(
                    "secondary vCPU{index} fatal run error"
                )));
            }
            if let Some(&action) = secondaries.shared.terminal.get() {
                return Err(guest_stop(probe, action));
            }
        }
        let max_exits = probe.config.max_exits;
        if self.exits >= max_exits {
            return Err(Stop::new(StopKind::Host, format!("exit cap {max_exits}")));
        }
        Ok((*probe.exit).reason)
    }

    /// The host wake a canceled exit answers, if any; a host stop ends the
    /// boot. Takes every wake's fired flag, or the next exit would answer a
    /// wake already served.
    #[inline]
    fn host_wake(&mut self, probe: &Probe<'_>) -> Result<Option<Wake>, Stop> {
        let watchdog_fired = &self.watchdog_fired;
        if let Some(reason) = probe.supervision.host_stop(watchdog_fired).reason() {
            return Err(Stop::new(StopKind::Host, reason));
        }
        let services = &probe.services;
        let input = services
            .input_control_wake
            .canceled(EXIT_CANCELED, watchdog_fired);
        let setup_input = self
            .automation
            .setup_input_host_wake
            .canceled_by_host_wake(EXIT_CANCELED, watchdog_fired);
        let agent = services
            .agent_service_wake
            .canceled_by_service_wake(EXIT_CANCELED, watchdog_fired);
        let vblank = services
            .gpu_vblank_wake
            .canceled_by_vblank_wake(EXIT_CANCELED, watchdog_fired);
        Ok(if input {
            Some(Wake::Input)
        } else {
            (setup_input || agent || vblank).then_some(Wake::Host)
        })
    }

    /// A guest exception (vcpu_exit.rs); one that cannot be handled ends the
    /// run as a failure. None: the guest repeats the access.
    unsafe fn on_exception(&mut self, probe: &mut Probe<'_>) -> Result<Option<Wake>, Stop> {
        let controls = self.secondary_vcpus.as_ref();
        let stopped = StoppedVcpu {
            vcpu: probe.vcpu,
            nested: probe.config.platform_cfg.fdt.nested_virtualization,
            exception: &(*probe.exit).exception,
            platform: probe.platform,
            guest_ram: probe.guest_ram,
            nvme_io_worker: probe.nvme_io_worker,
            drain: &mut self.drain,
            controls: controls.map_or(&[], |set| set.shared.controls.as_slice()),
        };
        match stopped.handle().map_err(Stop::failed)? {
            Handled::Retry => return Ok(None),
            Handled::Device { uart_write: true } => self.automation.gate.mark_serial_output_dirty(),
            Handled::Unlocked | Handled::Device { .. } => {}
            Handled::CpuOff => {
                hv_vcpu_set_reg(probe.vcpu, HV_REG_X0, PSCI_NOT_SUPPORTED);
            }
            Handled::Terminal(action) => return Err(guest_stop(probe, action)),
        }
        Ok(Some(Wake::Guest))
    }

    /// The automation pass when one is due, then what input.ctl asked for.
    unsafe fn after_exit(&mut self, probe: &mut Probe<'_>, wake: Wake) -> Result<(), Stop> {
        let tick = Instant::now();
        let due = wake != Wake::Guest
            || self.automation.ramfb_sample_loop.due(tick)
            || self.automation.live_display_exporter.due(tick)
            || probe.services.live_input.poll_due(tick);
        if !self.automation.gate.should_check(due) {
            return Ok(());
        }
        if let Some(reason) = self.automation_tick(probe, wake == Wake::Input) {
            return Err(Stop::new(StopKind::Host, reason));
        }
        // All taken before a Reset: live_input outlives this boot.
        let live_input = &mut probe.services.live_input;
        let reset = live_input.take_host_reset();
        let pause = live_input.take_host_pause();
        self.suspend_requested |= live_input.take_host_suspend(false);
        self.save_requested = live_input.take_host_save().or(self.save_requested.take());
        if reset {
            return Err(host_reset());
        }
        match crate::pause_gate::request(pause, false) {
            // Paused at the top of the next pass, before vCPU0 runs again.
            crate::pause_gate::Request::Pause => self.pause_requested = true,
            crate::pause_gate::Request::AlreadyRunning => crate::pause_gate::answer_running(),
            _ => {}
        }
        Ok(())
    }
}

/// The app's Reset ends the boot exactly as the guest's PSCI SYSTEM_RESET
/// does, so the runtime recreates the helper.
fn host_reset() -> Stop {
    Stop::new(StopKind::Reset, "host reset (input.ctl RESET)")
}

/// The guest's SYSTEM_OFF or SYSTEM_RESET, from any vCPU. A power-off that
/// answers a restart asked for through input.ctl counts as the reset.
fn guest_stop(probe: &Probe<'_>, action: PsciTerminalAction) -> Stop {
    let off = action == PsciTerminalAction::SystemOff;
    if off && probe.services.live_input.restarts(Instant::now()) {
        return Stop::guest(PsciTerminalAction::SystemReset);
    }
    Stop::guest(action)
}
