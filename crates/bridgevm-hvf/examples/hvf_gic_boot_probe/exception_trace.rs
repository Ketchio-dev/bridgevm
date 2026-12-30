//! Trapped system registers.

use crate::*;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct SysRegTrap {
    pub(crate) op0: u8,
    pub(crate) op1: u8,
    pub(crate) crn: u8,
    pub(crate) crm: u8,
    pub(crate) op2: u8,
    pub(crate) rt: u32,
    pub(crate) is_read: bool,
}

impl SysRegTrap {
    pub(crate) fn decode(esr: u64) -> Self {
        let iss = esr & 0x01ff_ffff;
        Self {
            op0: ((iss >> 20) & 0x3) as u8,
            op2: ((iss >> 17) & 0x7) as u8,
            op1: ((iss >> 14) & 0x7) as u8,
            crn: ((iss >> 10) & 0xf) as u8,
            rt: ((iss >> 5) & 0x1f) as u32,
            crm: ((iss >> 1) & 0xf) as u8,
            is_read: (iss & 1) != 0,
        }
    }
    pub(crate) fn describe(self) -> String {
        let dir = if self.is_read { "MRS" } else { "MSR" };
        format!(
            "{dir} S{}_{}_C{}_C{}_{}, Rt=x{}",
            self.op0,
            self.op1,
            self.crn,
            self.crm,
            self.op2,
            self.rt
        )
    }
}

pub(crate) unsafe fn emulate_debug_os_lock_sysreg(vcpu: HvVcpuT, trap: SysRegTrap) -> bool {
    match (
        trap.op0,
        trap.op1,
        trap.crn,
        trap.crm,
        trap.op2,
        trap.is_read,
    ) {
        // KVM switches the virtual timer controls and debug interrupt state.
        // Only forward its two trapped EL2 accesses to HVF's guest register bank.
        (2, 0, 0, 2, 0, read) | (3, 4, 14, 1, 0, read)
            if read_reg(vcpu, HV_REG_CPSR) & 0xc == 0x8 =>
        {
            let reg = if trap.op0 == 2 {
                HV_SYS_REG_MDCCINT_EL1
            } else {
                HV_SYS_REG_CNTHCTL_EL2
            };
            let rt = HV_REG_X0 + trap.rt;
            if read {
                let mut value = 0;
                hv_vcpu_get_sys_reg(vcpu, reg, &mut value) == 0
                    && (trap.rt == 31 || hv_vcpu_set_reg(vcpu, rt, value) == 0)
            } else {
                let value = if trap.rt == 31 { 0 } else { read_reg(vcpu, rt) };
                hv_vcpu_set_sys_reg(vcpu, reg, value) == 0
            }
        }
        // Linux clears the Arm debug OS lock / double lock while bringing up
        // debug infrastructure. HVF traps these implementation-defined debug
        // registers; treating the writes as no-ops and reads as unlocked lets
        // the guest proceed without exposing host debug state.
        (2, 0, 1, 0, 4, false) | (2, 0, 1, 3, 4, false) => true,
        (2, 0, 1, 1, 4, true) | (2, 0, 1, 3, 4, true) => {
            if trap.rt != 31 {
                hv_vcpu_set_reg(vcpu, HV_REG_X0 + trap.rt, 0);
            }
            true
        }
        // PMCCNTR_EL0: winload measures CPU frequency with cycle-counter
        // deltas and __fastfail()s (BRK #0xf004) when the delta is zero
        // (MRS x9,S3_3_C9_C13_0; MUL; CBNZ; BRK). A counter that actually
        // advances is required -- scale the 24 MHz host timebase up to a
        // plausible CPU clock. This and the PMU/CNTPCT arms below were only
        // seen trapping without the in-kernel GIC; they stay so such a trap is
        // answered instead of stopping the VM.
        (3, 3, 9, 13, 0, true) => {
            if trap.rt != 31 {
                let cycles = crate::host_time_ticks().wrapping_mul(100);
                hv_vcpu_set_reg(vcpu, HV_REG_X0 + trap.rt, cycles);
            }
            true
        }
        // Remaining PMU group (PMCR/PMSELR/PMXEVCNTR/...): Windows reads
        // them during kernel bringup. RAZ/WI matches a PMU that counts
        // nothing.
        (3, 3, 9, 12..=14, _, is_read) | (3, 0, 9, 14, _, is_read) => {
            if is_read && trap.rt != 31 {
                hv_vcpu_set_reg(vcpu, HV_REG_X0 + trap.rt, 0);
            }
            true
        }
        (3, 3, 14, 15, 7, is_read) => {
            // PMCCFILTR_EL0.
            if is_read && trap.rt != 31 {
                hv_vcpu_set_reg(vcpu, HV_REG_X0 + trap.rt, 0);
            }
            true
        }
        // CNTPCT_EL0: ntoskrnl reads the physical counter once past timer
        // bringup. The host timebase ticks at the advertised CNTFRQ
        // (24 MHz), so mach_absolute_time IS the counter, less the pause offset
        // that CNTVCT_EL0 leaves out too (pause_gate).
        (3, 3, 14, 0, 1, true) => {
            if trap.rt != 31 {
                let ticks = crate::pause_gate::GATE
                    .guest_count(crate::host_time_ticks());
                hv_vcpu_set_reg(vcpu, HV_REG_X0 + trap.rt, ticks);
            }
            true
        }
        _ => false,
    }
}
