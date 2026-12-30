//! The guest exceptions vCPU0 and the secondaries handle alike: device
//! accesses, SMCCC calls and trapped system registers.

use crate::*;
use bridgevm_hvf::nvme::NvmeIoWorker;

/// What a handled exception leaves to the vCPU's run loop.
pub(crate) enum Handled {
    /// A framebuffer page's first write; the guest repeats it.
    Retry,
    /// Done without the platform lock.
    Unlocked,
    /// A device access under the platform lock.
    Device { uart_write: bool },
    /// PSCI CPU_OFF.
    CpuOff,
    /// PSCI SYSTEM_OFF or SYSTEM_RESET.
    Terminal(PsciTerminalAction),
}

/// One stopped vCPU and what its thread works with.
pub(crate) struct StoppedVcpu<'a> {
    pub(crate) vcpu: HvVcpuT,
    pub(crate) nested: bool,
    pub(crate) exception: &'a HvVcpuExitException,
    pub(crate) platform: &'a Mutex<VirtPlatform>,
    pub(crate) guest_ram: &'a mut MappedRam,
    pub(crate) nvme_io_worker: &'a mut NvmeIoWorker,
    pub(crate) drain: &'a mut InterruptDrain,
    /// The secondaries, for PSCI.
    pub(crate) controls: &'a [Arc<VcpuControl>],
}

impl StoppedVcpu<'_> {
    /// Handles the exception; an `Err` ends the run.
    ///
    /// # Safety
    /// The calling thread owns `vcpu`, which stopped with `exception`, and
    /// `guest_ram` is the live guest RAM mapping.
    #[inline]
    pub(crate) unsafe fn handle(self) -> Result<Handled, String> {
        let vcpu = self.vcpu;
        let esr = self.exception.syndrome;
        let pc = read_reg(vcpu, HV_REG_PC);
        let handled = match (esr >> 26) & 0x3f {
            EC_DATA_ABORT => self.data_abort(pc),
            // HVF reports the PC already past the `hvc`, unlike a data abort's.
            EC_HVC => return Ok(smccc_call(vcpu, self.controls)),
            // PSCI from an EL2 guest uses SMC. Its PC is still on the call.
            EC_SMC if self.nested => Ok(smccc_call(vcpu, self.controls)),
            EC_SYS_REG_TRAP => {
                let trap = SysRegTrap::decode(esr);
                if emulate_debug_os_lock_sysreg(vcpu, trap) {
                    Ok(Handled::Unlocked)
                } else {
                    Err(format!("unsupported system register trap {}", trap.describe()))
                }
            }
            ec => Err(format!("exception EC {ec:#x}")),
        }
        .map_err(|error| format!("{error} ESR {esr:#x} @ PC {pc:#x}"))?;
        if !matches!(handled, Handled::Retry) {
            hv_vcpu_set_reg(vcpu, HV_REG_PC, pc.wrapping_add(4));
        }
        Ok(handled)
    }

    #[inline]
    unsafe fn data_abort(self, pc: u64) -> Result<Handled, String> {
        let Self {
            vcpu,
            exception,
            platform,
            guest_ram,
            nvme_io_worker,
            drain,
            ..
        } = self;
        let (esr, ipa) = (exception.syndrome, exception.physical_address);
        if guest_ram.host_ptr(ipa, 1).is_some()
            && crate::ramfb_dirty_watch::FB_WATCH.take_write_fault(ipa, esr)
        {
            return Ok(Handled::Retry);
        }
        let access = match DataAbort::decode(esr) {
            Ok(access) => access,
            Err(_) if is_reset_gpu_bar2_store(vcpu, pc, exception, guest_ram, platform) => {
                return Ok(Handled::Unlocked)
            }
            Err(error) => return Err(format!("{error} IPA {ipa:#x}")),
        };
        let size = access.size;
        let op = if access.write {
            let value = mmio_store_value(vcpu, access);
            if crate::gpu_queue_thread::kick_without_lock(ipa, value) {
                return Ok(Handled::Unlocked);
            }
            MmioOp::Write { size, value }
        } else {
            MmioOp::Read { size }
        };
        let lock = || lock_platform(platform, HoldSite::Mmio(ipa));
        let (outcome, pending, nvme_io, gpu_copy) = {
            let mut platform = lock();
            platform.set_host_now(Instant::now());
            let (outcome, post_drain) = platform.on_mmio_with_post_drain(ipa, op, guest_ram);
            refresh_on_ecam_write(&platform, ipa, access.write);
            let pending = drain.prepare_after_mmio(&mut platform, guest_ram, post_drain);
            // SAFETY: the transfers run only on nvme_io_worker or, if it cannot
            // run them, in guest_ram. Both map the guest RAM backing, which is
            // unmapped only after every vCPU's worker is joined.
            let nvme_io = platform.take_nvme_io();
            (outcome, pending, nvme_io, platform.take_virtio_gpu_copy())
        };
        pending.and_then(|()| drain.finish())?;
        // NVMe reads, writes and TRIM run on this vCPU's worker, unlocked.
        // Finished within NVME_IO_WAIT, a second hold posts them here;
        // otherwise the drain FLUSH_DONE_HOOK asks for does.
        if nvme_io.is_some_and(|io| {
            nvme_io_worker.run(io, &*guest_ram, bridgevm_hvf::nvme::NVME_IO_WAIT)
        }) {
            let pending = drain.prepare(&mut lock(), guest_ram);
            pending.and_then(|()| drain.finish())?;
        }
        // So does a virtio-gpu 2D copy, on this thread (gpu_unlocked_copy.rs).
        drain.run_gpu_copies(gpu_copy, lock, guest_ram)?;
        if !access.write {
            let value = match outcome {
                MmioOutcome::ReadValue(value) => value,
                _ => 0,
            };
            write_mmio_read(vcpu, access, value);
        }
        Ok(Handled::Device {
            uart_write: access.write && machine::UART.contains(ipa),
        })
    }
}

/// SMCCC through HVC: PSCI (the DTB's method is "hvc") and ARM TRNG, which
/// the firmware's RngDxe uses.
unsafe fn smccc_call(vcpu: HvVcpuT, controls: &[Arc<VcpuControl>]) -> Handled {
    let argument = |index| read_reg(vcpu, HV_REG_X0 + index);
    let result = match argument(0) & 0xffff_ffff {
        SMCCC_VERSION => 0x1_0001,
        PSCI_VERSION => 0x1_0001,
        PSCI_FEATURES => psci_features(argument(1)),
        PSCI_CPU_ON_32 | PSCI_CPU_ON_64 => {
            psci_cpu_on(controls, argument(1), argument(2), argument(3))
        }
        PSCI_CPU_OFF => return Handled::CpuOff,
        PSCI_AFFINITY_INFO_32 | PSCI_AFFINITY_INFO_64 => {
            psci_affinity_info(controls, argument(1), argument(2))
        }
        PSCI_SYSTEM_OFF => return Handled::Terminal(PsciTerminalAction::SystemOff),
        PSCI_SYSTEM_RESET => return Handled::Terminal(PsciTerminalAction::SystemReset),
        id if crate::trng_dispatch::handle_trng_hvc(vcpu, id) => return Handled::Unlocked,
        _ => PSCI_NOT_SUPPORTED,
    };
    hv_vcpu_set_reg(vcpu, HV_REG_X0, result);
    Handled::Unlocked
}
