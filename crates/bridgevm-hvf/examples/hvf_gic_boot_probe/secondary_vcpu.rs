//! Secondary vCPU creation, PSCI handling, and run-loop execution.

use crate::*;
use bridgevm_hvf::checkpoint::VcpuRegisterBundle;
use bridgevm_hvf::nvme::NvmeIoWorker;

pub(crate) fn secondary_vcpu_thread(control: &VcpuControl, shared: &SecondaryShared) {
    let mut vcpu: HvVcpuT = 0;
    let mut exit: *mut HvVcpuExit = null_mut();
    let mut _vcpu_guard: Option<HvVcpuGuard> = None;
    let mut guest_ram = MappedRam {
        base: machine::RAM_BASE,
        ptr: shared.ram_base as *mut u8,
        len: shared.ram_size,
    };
    // This vCPU's NVMe transfer thread; joined when this thread ends, which
    // the primary waits for before the RAM backing goes.
    let mut nvme_io_worker = vcpu_nvme_io_worker(control.index, shared.ram_base, shared.ram_size);
    let mut drain = InterruptDrain::default();
    let mut exits = 0u64;

    let lock_state = || control.state.lock().expect("secondary vCPU state mutex");
    let mut state = lock_state();
    loop {
        while *state == PsciState::Off && !shared.shutdown.load(Ordering::SeqCst) {
            state = control
                .condvar
                .wait(state)
                .expect("secondary vCPU state condvar");
        }
        if shared.shutdown.load(Ordering::SeqCst) {
            break;
        }
        match *state {
            PsciState::Off => continue,
            PsciState::OnPending => {
                let entry = control.entry.load(Ordering::SeqCst);
                let context = control.context.load(Ordering::SeqCst);
                drop(state);
                if vcpu == 0 {
                    let (created_vcpu, created_exit, guard) = create_secondary_hvf_vcpu(control);
                    vcpu = created_vcpu;
                    exit = created_exit;
                    _vcpu_guard = Some(guard);
                    control.publish_vcpu(vcpu);
                }
                reset_vcpu(vcpu, control.mpidr, entry, context);
                let resume = control.resume.lock().expect("secondary resume mutex").take();
                if resume.is_some_and(|resume| !resume.run(vcpu)) {
                    state = lock_state();
                    break;
                }
                state = lock_state();
                *state = PsciState::On;
                drop(state);
            }
            PsciState::On => drop(state),
        }
        let stop = run_secondary_until_parked(SecondaryRunLoopContext {
            vcpu,
            exit,
            guest_ram: &mut guest_ram,
            nvme_io_worker: &mut nvme_io_worker,
            drain: &mut drain,
            control,
            shared,
            exits: &mut exits,
        });
        state = lock_state();
        if stop {
            break;
        }
    }
    drop(state);
    if vcpu != 0 {
        print_vcpu_registers(control.index, vcpu, exits);
        // Withdraw under the same mutex used by shutdown before the guard can
        // destroy the HVF object. This closes both the stale-value and
        // load-versus-destroy races on early secondary-thread exits.
        control.withdraw_vcpu(vcpu);
    }
}

pub(crate) fn create_secondary_hvf_vcpu(
    control: &VcpuControl,
) -> (HvVcpuT, *mut HvVcpuExit, HvVcpuGuard) {
    let mut vcpu: HvVcpuT = 0;
    let mut exit: *mut HvVcpuExit = null_mut();
    unsafe {
        assert_eq!(
            hv_vcpu_create(&mut vcpu, &mut exit, null_mut()),
            0,
            "hv_vcpu_create secondary vCPU{}",
            control.index
        );
    }
    let guard = HvVcpuGuard { vcpu };
    hide_sme(vcpu);
    unsafe {
        assert_eq!(
            hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_MPIDR_EL1, control.mpidr),
            0,
            "set secondary MPIDR_EL1"
        );
    }
    (vcpu, exit, guard)
}

pub(crate) struct SecondaryRunLoopContext<'a> {
    pub(crate) vcpu: HvVcpuT,
    pub(crate) exit: *mut HvVcpuExit,
    pub(crate) guest_ram: &'a mut MappedRam,
    pub(crate) nvme_io_worker: &'a mut NvmeIoWorker,
    pub(crate) drain: &'a mut InterruptDrain,
    pub(crate) control: &'a VcpuControl,
    pub(crate) shared: &'a SecondaryShared,
    pub(crate) exits: &'a mut u64,
}

/// Runs this secondary until it parks (PSCI CPU_OFF: `false`) or must stop
/// (shutdown, a terminal PSCI call, an error: `true`).
pub(crate) fn run_secondary_until_parked(mut context: SecondaryRunLoopContext<'_>) -> bool {
    // A pause waits for every vCPU in this loop to park (pause_gate.rs).
    let _in_run_loop = crate::pause_gate::GATE.enter_run_loop();
    let mut offset_version = 0u64;
    loop {
        if let Err(stop) = context.pass(&mut offset_version) {
            return stop;
        }
    }
}

/// Where a secondary's run loop goes after an exit it handled; a step's `Err`
/// leaves the loop with `run_secondary_until_parked`'s result.
enum Next {
    /// Straight back into hv_vcpu_run.
    Run,
    /// Through the exit cap first.
    CheckExitCap,
}

impl SecondaryRunLoopContext<'_> {
    /// Pre-run work, one hv_vcpu_run and its exit, then the exit cap.
    #[inline]
    fn pass(&mut self, offset_version: &mut u64) -> Result<(), bool> {
        self.before_run(offset_version)?;
        let reason = self.run_once()?;
        if let Next::Run = self.on_exit(reason)? {
            return Ok(());
        }
        let max_exits = self.shared.max_exits;
        if *self.exits >= max_exits {
            return Err(self.fail(format_args!("exit cap {max_exits}")));
        }
        Ok(())
    }

    /// This vCPU cannot go on: the whole VM stops.
    #[cold]
    fn fail(&self, why: std::fmt::Arguments<'_>) -> bool {
        self.control.fail(self.shared.primary_vcpu, why);
        true
    }

    /// Shutdown and the pause gate, then the pre-run drain when one is due.
    fn before_run(&mut self, offset_version: &mut u64) -> Result<(), bool> {
        let (vcpu, index) = (self.vcpu, self.control.index);
        if self.shared.shutdown.load(Ordering::SeqCst) {
            return Err(true);
        }
        // SAFETY: this thread owns `vcpu` and is outside hv_vcpu_run.
        crate::pause_gate::GATE.before_run(
            offset_version,
            |offset| unsafe { crate::pause_gate::set_vtimer_offset(vcpu, offset) },
            || (index, VcpuRegisterBundle::capture(vcpu)),
        );
        if self.shared.shutdown.load(Ordering::SeqCst) {
            return Err(true);
        }
        crate::vcpu_latency::before_run();
        // One drain after any secondary's MMIO; vCPU0 drains before every run.
        if self.shared.pre_run_drain_pending.swap(false, Ordering::AcqRel) {
            let prepared = {
                let mut platform = lock_platform(&self.shared.platform, HoldSite::PreRun);
                self.drain.prepare(&mut platform, self.guest_ram)
            };
            let delivered = prepared.and_then(|()| self.drain.finish());
            delivered.map_err(|error| self.fail(format_args!("{error}")))?;
        }
        Ok(())
    }

    /// One hv_vcpu_run, counted; a failed run ends the thread.
    #[inline]
    fn run_once(&mut self) -> Result<u32, bool> {
        let (vcpu, exit) = (self.vcpu, self.exit);
        let run_status = unsafe { hv_vcpu_run(vcpu) };
        if run_status != 0 {
            return Err(self.fail(format_args!("hv_vcpu_run error {run_status:#x}")));
        }
        let reason = unsafe { (*exit).reason };
        *self.exits += 1;
        Ok(reason)
    }

    /// One exit by class.
    #[inline]
    fn on_exit(&mut self, reason: u32) -> Result<Next, bool> {
        let vcpu = self.vcpu;
        match reason {
            EXIT_CANCELED if self.shared.shutdown.load(Ordering::SeqCst) => return Err(true),
            EXIT_CANCELED => return Ok(Next::Run),
            EXIT_VTIMER => {
                unsafe {
                    hv_vcpu_set_vtimer_mask(vcpu, true);
                }
                return Ok(Next::Run);
            }
            EXIT_EXCEPTION => {}
            _ => return Err(self.fail(format_args!("stopped on exit reason {reason}"))),
        }
        let stopped = StoppedVcpu {
            vcpu,
            // SAFETY: HVF's exit record of this thread's vCPU, outside hv_vcpu_run.
            exception: unsafe { &(*self.exit).exception },
            platform: &self.shared.platform,
            guest_ram: self.guest_ram,
            nvme_io_worker: self.nvme_io_worker,
            drain: self.drain,
            controls: &self.shared.controls,
        };
        // SAFETY: this thread owns `vcpu`; `guest_ram` maps the RAM backing,
        // which the primary unmaps only after it has joined this thread.
        match unsafe { stopped.handle() } {
            Ok(Handled::Retry) => return Ok(Next::Run),
            Ok(Handled::Unlocked) => {}
            Ok(Handled::Device { .. }) => {
                self.shared.pre_run_drain_pending.store(true, Ordering::Release);
            }
            Ok(Handled::CpuOff) => {
                *self.control.state.lock().expect("secondary PSCI state mutex") = PsciState::Off;
                return Err(false);
            }
            // PSCI lets any CPU stop the VM; the primary's run loop does it.
            Ok(Handled::Terminal(action)) => {
                let _ = self.shared.terminal.set(action);
                // SAFETY: the primary owns its vCPU until this thread is joined.
                unsafe { hv_vcpus_exit(&self.shared.primary_vcpu, 1) };
                return Err(true);
            }
            Err(error) => return Err(self.fail(format_args!("{error}"))),
        }
        Ok(Next::CheckExitCap)
    }
}
