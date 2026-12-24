//! vCPU0's run loop and exit dispatch for one boot. An exit either stops
//! the boot, goes straight back to HVF or passes through automation.

#[path = "automation_stop.rs"]
mod automation_stop;
#[path = "automation_tick.rs"]
mod automation_tick;
#[cfg(test)]
#[path = "automation_tick_tests.rs"]
mod automation_tick_tests;
#[path = "cpu0_mmio.rs"]
mod cpu0_mmio;
#[path = "input_prepare.rs"]
mod input_prepare;

use super::{psci_stop_reason, BootGeneration, Probe, ProbeServices};
use crate::*;

/// An interrupt delivery prepared under the platform lock.
type PreparedDelivery = Result<PendingDrainDelivery, SpiDeliveryError>;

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
        let mut drain_pc = 0u64;
        hv_vcpu_get_reg(vcpu, HV_REG_PC, &mut drain_pc);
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
        let pending = self.drain_stats.prepare_primary_pre_run(
            probe.platform,
            probe.guest_ram,
            self.smp_trace.as_deref(),
            probe.services.kd_serial_bridge.as_mut(),
            self.drain_trace,
            DrainContext::pre_run(self.exits, drain_pc),
        );
        self.deliver(probe.fatal_vcpu_run_error, pending)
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
                self.smp_trace.as_deref(),
                0,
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
                    self.smp_trace.as_deref(),
                    0,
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
        let saved = crate::suspend::state_path()
            .ok_or_else(|| std::io::Error::other("this VM has no suspend file"))
            .and_then(|path| self.save_stopped(probe, &path).map(|()| path));
        match saved {
            Ok(path) => {
                println!(
                    "BVSUSPEND saved ms={} path={}",
                    started.elapsed().as_millis(),
                    path.display()
                );
                // The secondaries leave the gate only to end.
                if let Some(set) = self.secondary_vcpus.as_ref() {
                    set.shutdown.store(true, Ordering::SeqCst);
                }
                crate::pause_gate::GATE.release_secondaries();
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
            .map_or(&[][..], |set| set.controls.as_slice());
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
            self.smp_trace.as_deref(),
            0,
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
        self.requested_system_reset = true;
        "host reset (input.ctl RESET)".into()
    }

    /// Completes a prepared interrupt delivery; a failed one stops the run.
    #[inline]
    fn deliver(&mut self, fatal: &mut bool, pending: PreparedDelivery) -> Result<(), String> {
        self.drain_stats
            .finish_prepared_interrupt_delivery(pending, self.drain_trace)
            .map_err(|error| error.stop_primary(fatal, &mut self.last_pc))
    }

    /// One hv_vcpu_run, counted; a terminal PSCI call a secondary forwarded
    /// stops the boot here.
    #[inline]
    unsafe fn run_vcpu0(&mut self, probe: &mut Probe<'_>) -> Result<u32, String> {
        let reason = match run_hvf_vcpu_once(probe.vcpu, probe.exit, self.secondary_vcpus.as_ref())
        {
            Ok(reason) => reason,
            Err(r) => {
                hv_vcpu_get_reg(probe.vcpu, HV_REG_PC, &mut self.last_pc);
                *probe.fatal_vcpu_run_error = true;
                return Err(r.to_string());
            }
        };
        self.exits = probe.supervision.boot_progress.count_exit(self.exits);
        if let Some(trace) = self.smp_trace.as_deref() {
            trace.cpu0_progress(self.exits);
        }
        if let Some((reason, reset)) = self
            .secondary_vcpus
            .as_ref()
            .and_then(SecondaryVcpuSet::psci_stop_reason)
        {
            self.psci_calls += 1;
            self.requested_system_reset = reset;
            return Err(reason);
        }
        Ok(reason)
    }

    /// Which host wakes this exit answers, each wake's fired flag consumed
    /// in this order, and a cancel's attribution (wake_coordinator). Returns
    /// whether an automation wake merged into the exit, and whether the
    /// input-control wake was one of them.
    #[inline]
    fn wake_cancels(&mut self, services: &ProbeServices, reason: u32) -> (bool, bool) {
        let watchdog_fired = &self.watchdog_fired;
        let automation = &self.automation;
        let sample_tick_canceled = automation
            .ramfb_sample_loop
            .canceled_by_sample_tick(reason, watchdog_fired);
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
        let automation_tick_canceled = sample_tick_canceled
            || setup_input_wake_canceled
            || service_wake_canceled
            || vblank_wake_canceled;
        if reason == EXIT_CANCELED {
            self.wake_cancel_claims
                .add(self.wake_coordinator.attribute_cancel(&[
                    (sample_tick_canceled, WakeReason::RamfbSample),
                    (setup_input_wake_canceled, WakeReason::SetupInput),
                    (service_wake_canceled, WakeReason::AgentConsole),
                    (vblank_wake_canceled, WakeReason::Vblank),
                    (
                        watchdog_fired.load(Ordering::SeqCst),
                        WakeReason::RebootWatchdog,
                    ),
                ]));
        }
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
                hv_vcpu_get_reg(vcpu, HV_REG_PC, &mut self.last_pc);
                return Err(reason.into());
            }
            if !automation_tick_canceled {
                self.surplus_canceled_exits += 1;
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
                hv_vcpu_get_reg(vcpu, HV_REG_PC, &mut self.last_pc);
                self.vtimer_exits += 1;
                hv_vcpu_set_vtimer_mask(vcpu, true);
                let max_exits = probe.config.max_exits;
                if self.exits >= max_exits {
                    return Err(format!("exit cap {max_exits}"));
                }
                Ok(AfterExit::RunAgain)
            }
            EXIT_EXCEPTION => self.on_exception(probe),
            _ => {
                hv_vcpu_get_reg(vcpu, HV_REG_PC, &mut self.last_pc);
                Err(format!("exit reason {reason}"))
            }
        }
    }

    /// A guest exception: its class picks the handler.
    unsafe fn on_exception(&mut self, probe: &mut Probe<'_>) -> Result<AfterExit, String> {
        let vcpu = probe.vcpu;
        let esr = (*probe.exit).exception.syndrome;
        let ec = (esr >> 26) & 0x3f;
        hv_vcpu_get_reg(vcpu, HV_REG_PC, &mut self.last_pc);
        let last_pc = self.last_pc;
        match ec {
            EC_DATA_ABORT => return self.on_data_abort(probe, esr),
            EC_HVC => self.on_hvc(vcpu)?,
            EC_SYS_REG_TRAP => self.on_sys_reg_trap(vcpu, esr)?,
            _ => {
                return Err(format!(
                    "exception EC {ec:#x} ESR {esr:#x} @ PC {last_pc:#x}"
                ))
            }
        }
        Ok(AfterExit::Automation)
    }

    /// A trapped system register: the debug and PMU registers are emulated,
    /// anything else stops the run.
    unsafe fn on_sys_reg_trap(&mut self, vcpu: HvVcpuT, esr: u64) -> Result<(), String> {
        let last_pc = self.last_pc;
        let trap = SysRegTrap::decode(esr);
        if !emulate_debug_os_lock_sysreg(vcpu, trap) {
            return Err(format!(
                "unsupported system register trap {} ESR {esr:#x} @ PC {last_pc:#x}",
                trap.describe()
            ));
        }
        hv_vcpu_set_reg(vcpu, HV_REG_PC, last_pc.wrapping_add(4));
        Ok(())
    }

    /// SMCCC through HVC: PSCI (DTB method = "hvc") + ARM TRNG (RngDxe uses it).
    unsafe fn on_hvc(&mut self, vcpu: HvVcpuT) -> Result<(), String> {
        let mut func = 0u64;
        hv_vcpu_get_reg(vcpu, HV_REG_X0, &mut func);
        match func & 0xffff_ffff {
            SMCCC_VERSION => {
                hv_vcpu_set_reg(vcpu, HV_REG_X0, 0x1_0001);
            } // SMCCC_VERSION 1.1
            PSCI_VERSION => {
                hv_vcpu_set_reg(vcpu, HV_REG_X0, 0x0001_0001);
            } // PSCI_VERSION 1.1
            PSCI_FEATURES => {
                let mut queried = 0u64;
                hv_vcpu_get_reg(vcpu, HV_REG_X0 + 1, &mut queried);
                hv_vcpu_set_reg(vcpu, HV_REG_X0, psci_features(queried));
            } // PSCI_FEATURES
            PSCI_CPU_ON_32 | PSCI_CPU_ON_64 => {
                let mut target = 0u64;
                let mut entry = 0u64;
                let mut context = 0u64;
                hv_vcpu_get_reg(vcpu, HV_REG_X0 + 1, &mut target);
                hv_vcpu_get_reg(vcpu, HV_REG_X0 + 2, &mut entry);
                hv_vcpu_get_reg(vcpu, HV_REG_X0 + 3, &mut context);
                let result = match self.secondary_vcpus.as_ref() {
                    Some(secondary_vcpus) => psci_cpu_on(
                        &secondary_vcpus.controls,
                        target,
                        entry,
                        context,
                        self.smp_trace.as_deref(),
                    ),
                    None => PSCI_NOT_SUPPORTED,
                };
                hv_vcpu_set_reg(vcpu, HV_REG_X0, result);
            }
            PSCI_CPU_OFF => {
                hv_vcpu_set_reg(vcpu, HV_REG_X0, PSCI_NOT_SUPPORTED);
            }
            PSCI_AFFINITY_INFO_32 | PSCI_AFFINITY_INFO_64 => {
                let mut target = 0u64;
                let mut level = 0u64;
                hv_vcpu_get_reg(vcpu, HV_REG_X0 + 1, &mut target);
                // X2 carries lowest_affinity_level; ignoring
                // it answered cluster queries as if they
                // named a single CPU.
                hv_vcpu_get_reg(vcpu, HV_REG_X0 + 2, &mut level);
                let controls = self
                    .secondary_vcpus
                    .as_ref()
                    .map(|vcpus| vcpus.controls.as_slice())
                    .unwrap_or(&[]);
                let result = psci_affinity_info(controls, target, level);
                hv_vcpu_set_reg(vcpu, HV_REG_X0, result);
            }
            id if crate::trng_dispatch::is_trng_function(id) => {
                crate::trng_dispatch::handle_trng_hvc(vcpu, id);
            }
            value if psci_terminal_action(value) == Some(PsciTerminalAction::SystemOff) => {
                self.psci_calls += 1;
                return Err(psci_stop_reason(PsciTerminalAction::SystemOff));
            }
            value if psci_terminal_action(value) == Some(PsciTerminalAction::SystemReset) => {
                self.psci_calls += 1;
                self.requested_system_reset = true;
                return Err(psci_stop_reason(PsciTerminalAction::SystemReset));
            }
            _ => {
                hv_vcpu_set_reg(vcpu, HV_REG_X0, PSCI_NOT_SUPPORTED);
            } // NOT_SUPPORTED
        }
        // HVF reports the HVC exit PC already PAST the `hvc` instruction
        // (unlike a data abort, where the PC is AT the faulting insn). So
        // do NOT advance again: +4 would skip the next instruction — e.g.
        // ArmCallHvc's `ldr x9, [sp], #0x10`, which was the RngDxe crash.
        hv_vcpu_set_reg(vcpu, HV_REG_PC, self.last_pc);
        self.psci_calls += 1;
        Ok(())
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
                || self.automation.ramfb_sample_loop.checkpoint_due_at(tick)
                || self.automation.live_display_exporter.due(tick)
                || probe.services.live_input.poll_due(tick),
        ) {
            let reason = self.automation_tick(probe, input_wake);
            host_reset = probe.services.live_input.take_host_reset();
            host_pause = probe.services.live_input.take_host_pause();
            self.suspend_requested |= probe.services.live_input.take_host_suspend();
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
        if crate::pause_gate::request(host_pause, false)
            == crate::pause_gate::Request::AlreadyRunning
        {
            crate::pause_gate::answer_running();
        }
        // Paused at the top of the next pass, before vCPU0 runs again.
        self.pause_requested |=
            crate::pause_gate::request(host_pause, false) == crate::pause_gate::Request::Pause;
        Ok(())
    }
}
