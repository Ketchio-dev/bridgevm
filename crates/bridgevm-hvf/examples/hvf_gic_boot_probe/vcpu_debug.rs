//! vCPU register reset, report and MMIO register transfer helpers.

use crate::*;

pub(crate) fn read_reg(vcpu: HvVcpuT, reg: u32) -> u64 {
    let mut value = 0u64;
    unsafe {
        hv_vcpu_get_reg(vcpu, reg, &mut value);
    }
    value
}

pub(crate) fn read_sys_reg(vcpu: HvVcpuT, reg: u16) -> u64 {
    let mut value = 0u64;
    unsafe {
        hv_vcpu_get_sys_reg(vcpu, reg, &mut value);
    }
    value
}

/// ID_AA64PFR1_EL1.SME: nonzero where the CPU has SME (M4 and later).
const PFR1_SME: u64 = 0xf << 24;

/// A saved VM has no SME state (ZA, ZT0, SMCR_EL1, TPIDR2_EL0), so no guest
/// sees SME: Linux would use it, and a later Windows may (11 26200 does not).
/// On the vCPU's own thread, before its first run.
pub(crate) fn hide_sme(vcpu: HvVcpuT) {
    let features = read_sys_reg(vcpu, HV_SYS_REG_ID_AA64PFR1_EL1);
    // SAFETY: a live vCPU of this thread, outside `hv_vcpu_run`. When the
    // write fails SME stays visible, which `sme_visible` finds at a save.
    unsafe { hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_ID_AA64PFR1_EL1, features & !PFR1_SME) };
}

/// Whether the guest sees SME after all.
pub(crate) fn sme_visible(vcpu: HvVcpuT) -> bool {
    read_sys_reg(vcpu, HV_SYS_REG_ID_AA64PFR1_EL1) & PFR1_SME != 0
}

/// Write the value of a decoded MMIO read to its destination register.
pub(crate) unsafe fn write_mmio_read(vcpu: HvVcpuT, access: DataAbort, value: u64) {
    if let Some(value) = access.read_result(value) {
        hv_vcpu_set_reg(vcpu, HV_REG_X0 + access.register, value);
    }
}

/// The value a decoded MMIO write stores, read from its source register.
pub(crate) unsafe fn mmio_store_value(vcpu: HvVcpuT, access: DataAbort) -> u64 {
    let mut value = 0;
    if access.register != 31 {
        hv_vcpu_get_reg(vcpu, HV_REG_X0 + access.register, &mut value);
    }
    value
}

/// One stopped vCPU's registers, for a bug report. Call on its own thread.
pub(crate) fn print_vcpu_registers(index: u64, vcpu: HvVcpuT, exits: u64) {
    let reg = |reg| read_reg(vcpu, reg);
    let sys = |reg| read_sys_reg(vcpu, reg);
    let (mut vtimer_offset, mut vtimer_masked) = (0u64, false);
    // SAFETY: Category 8 - the calling thread owns the stopped `vcpu`; both
    // outputs are stack locals.
    unsafe {
        hv_vcpu_get_vtimer_offset(vcpu, &mut vtimer_offset);
        hv_vcpu_get_vtimer_mask(vcpu, &mut vtimer_masked);
    }
    println!(
        "REGS: cpu={index} exits={exits} pc={:#x} lr={:#x} fp={:#x} sp_el0={:#x} sp_el1={:#x} cpsr={:#x} \
         sctlr={:#x} ttbr0={:#x} ttbr1={:#x} vbar={:#x} elr={:#x} esr={:#x} far={:#x} \
         cntv_ctl={:#x} cntv_cval={:#x} guest_count={:#x} vtimer_masked={vtimer_masked}",
        reg(HV_REG_PC),
        reg(HV_REG_LR),
        reg(HV_REG_FP),
        sys(HV_SYS_REG_SP_EL0),
        sys(HV_SYS_REG_SP_EL1),
        reg(HV_REG_CPSR),
        sys(HV_SYS_REG_SCTLR_EL1),
        sys(HV_SYS_REG_TTBR0_EL1),
        sys(HV_SYS_REG_TTBR1_EL1),
        sys(HV_SYS_REG_VBAR_EL1),
        sys(HV_SYS_REG_ELR_EL1),
        sys(HV_SYS_REG_ESR_EL1),
        sys(HV_SYS_REG_FAR_EL1),
        sys(HV_SYS_REG_CNTV_CTL_EL0),
        sys(HV_SYS_REG_CNTV_CVAL_EL0),
        host_cntvct().wrapping_sub(vtimer_offset),
    );
}

/// The state a CPU starts in, at its reset or CPU_ON: at `entry` with `x0`.
/// Call on the vCPU's own thread, outside `hv_vcpu_run`.
pub(crate) fn reset_vcpu(vcpu: HvVcpuT, mpidr: u64, entry: u64, x0: u64, nested: bool) {
    // SAFETY: Category 8 - FFI boundary. `vcpu` is the live HVF vCPU handle
    // reset on the run-loop thread while it is not inside `hv_vcpu_run`; all
    // register identifiers are HVF constants, and every output pointer below
    // is a stack local valid for the duration of its call.
    unsafe {
        for reg in HV_REG_X0..=HV_REG_LR {
            hv_vcpu_set_reg(vcpu, reg, 0);
        }
        for reg in [
            HV_SYS_REG_SCTLR_EL1,
            HV_SYS_REG_TTBR0_EL1,
            HV_SYS_REG_TTBR1_EL1,
            HV_SYS_REG_TCR_EL1,
            HV_SYS_REG_SPSR_EL1,
            HV_SYS_REG_ELR_EL1,
            HV_SYS_REG_ESR_EL1,
            HV_SYS_REG_FAR_EL1,
            HV_SYS_REG_MAIR_EL1,
            HV_SYS_REG_VBAR_EL1,
            HV_SYS_REG_SP_EL0,
            HV_SYS_REG_SP_EL1,
            HV_SYS_REG_CNTP_CTL_EL0,
            HV_SYS_REG_CNTP_CVAL_EL0,
            HV_SYS_REG_CNTV_CTL_EL0,
            HV_SYS_REG_CNTV_CVAL_EL0,
        ] {
            hv_vcpu_set_sys_reg(vcpu, reg, 0);
        }
        hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_MPIDR_EL1, mpidr);
        // PMUVer 1: a PMUv3, whose registers exception_trace.rs answers.
        let dfr0 = read_sys_reg(vcpu, HV_SYS_REG_ID_AA64DFR0_EL1) & !(0xf << 8) | (0x1 << 8);
        hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_ID_AA64DFR0_EL1, dfr0);
        hv_vcpu_set_reg(vcpu, HV_REG_PC, entry);
        if nested {
            // Linux initializes LORC_EL1 when FEAT_LOR is advertised. HVF
            // cannot supply this register to a guest hypervisor.
            let mmfr1 = read_sys_reg(vcpu, HV_SYS_REG_ID_AA64MMFR1_EL1);
            hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_ID_AA64MMFR1_EL1, mmfr1 & !(0xf << 16));
            for (reg, value) in [
                (HV_SYS_REG_SCTLR_EL2, 0),
                (HV_SYS_REG_HCR_EL2, 1 << 31), // AArch64 EL1
                (HV_SYS_REG_CPTR_EL2, 0x33ff), // RES1 bits, no FP trap
                (HV_SYS_REG_CNTHCTL_EL2, 3),   // EL1 physical counter and timer access
                (HV_SYS_REG_CNTVOFF_EL2, 0),
                (HV_SYS_REG_CNTHP_CTL_EL2, 0),
            ] {
                hv_vcpu_set_sys_reg(vcpu, reg, value);
            }
        }
        let cpsr = if nested { EL2H_MASKED } else { EL1H_MASKED };
        hv_vcpu_set_reg(vcpu, HV_REG_CPSR, cpsr);
        hv_vcpu_set_reg(vcpu, HV_REG_X0, x0);
        hv_vcpu_set_vtimer_mask(vcpu, false);
    }
}

// Boot with DAIF masked on primary reset and secondary CPU_ON.
const EL1H_MASKED: u64 = 0x3c5;
const EL2H_MASKED: u64 = 0x3c9;

