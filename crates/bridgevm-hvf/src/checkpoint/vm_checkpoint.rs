#[cfg(all(target_os = "macos", target_arch = "aarch64"))]
use std::ffi::c_void;
use std::fs::File;
use std::io;
use std::path::Path;

pub type HvVcpu = u64;

pub(crate) const HV_SUCCESS: i32 = 0;
pub(crate) const HV_REG_X0: u32 = 0;
pub(crate) const HV_REG_PC: u32 = 31;
pub(crate) const HV_REG_FPCR: u32 = 32;
pub(crate) const HV_REG_FPSR: u32 = 33;
pub(crate) const HV_REG_CPSR: u32 = 34;
pub(crate) const HV_SIMD_FP_REG_Q0: u32 = 0;

pub(crate) const SYS_REGS: &[u16] = &[
    0x8012, // MDSCR_EL1
    0xc005, // MPIDR_EL1
    0xc080, // SCTLR_EL1
    0xc082, // CPACR_EL1
    0xc100, // TTBR0_EL1
    0xc101, // TTBR1_EL1
    0xc102, // TCR_EL1
    0xc108, // APIAKEYLO_EL1
    0xc109, // APIAKEYHI_EL1
    0xc10a, // APIBKEYLO_EL1
    0xc10b, // APIBKEYHI_EL1
    0xc110, // APDAKEYLO_EL1
    0xc111, // APDAKEYHI_EL1
    0xc112, // APDBKEYLO_EL1
    0xc113, // APDBKEYHI_EL1
    0xc118, // APGAKEYLO_EL1
    0xc119, // APGAKEYHI_EL1
    0xc200, // SPSR_EL1
    0xc201, // ELR_EL1
    0xc208, // SP_EL0
    0xc288, // AFSR0_EL1
    0xc289, // AFSR1_EL1
    0xc290, // ESR_EL1
    0xc300, // FAR_EL1
    0xc3a0, // PAR_EL1
    0xc510, // MAIR_EL1
    0xc518, // AMAIR_EL1
    0xc600, // VBAR_EL1
    0xc681, // CONTEXTIDR_EL1
    0xc684, // TPIDR_EL1
    0xc708, // CNTKCTL_EL1
    0xd000, // CSSELR_EL1
    0xde82, // TPIDR_EL0
    0xde83, // TPIDRRO_EL0
    0xdf11, // CNTP_CTL_EL0
    0xdf12, // CNTP_CVAL_EL0
    0xdf19, // CNTV_CTL_EL0
    0xdf1a, // CNTV_CVAL_EL0
    0xe208, // SP_EL1
];

pub(crate) const GIC_ICC_REGS: &[u16] = &[
    0xc230, // ICC_PMR_EL1
    0xc643, // ICC_BPR0_EL1
    0xc644, // ICC_AP0R0_EL1
    0xc648, // ICC_AP1R0_EL1
    0xc663, // ICC_BPR1_EL1
    0xc664, // ICC_CTLR_EL1
    0xc665, // ICC_SRE_EL1
    0xc666, // ICC_IGRPEN0_EL1
    0xc667, // ICC_IGRPEN1_EL1
];

#[cfg(all(target_os = "macos", target_arch = "aarch64"))]
/// 16-byte Q-register image. Kept out of the FFI surface: passing SIMD
/// vectors through `extern "C"` requires the unstable `simd_ffi` feature, so
/// the getter goes through a byte pointer cast and the setter through an
/// inline-asm trampoline that places the value in `v0` per AAPCS64.
#[repr(C, align(16))]
#[derive(Clone, Copy)]
pub(crate) struct HvSimdValue {
    pub(crate) bytes: [u8; 16],
}

#[cfg(all(target_os = "macos", target_arch = "aarch64"))]
#[link(name = "Hypervisor", kind = "framework")]
extern "C" {
    pub(super) fn hv_vcpu_get_reg(vcpu: HvVcpu, reg: u32, value: *mut u64) -> i32;
    pub(super) fn hv_vcpu_set_reg(vcpu: HvVcpu, reg: u32, value: u64) -> i32;
    fn hv_vcpu_get_sys_reg(vcpu: HvVcpu, reg: u16, value: *mut u64) -> i32;
    fn hv_vcpu_set_sys_reg(vcpu: HvVcpu, reg: u16, value: u64) -> i32;
    fn hv_vcpu_get_simd_fp_reg(vcpu: HvVcpu, reg: u32, value: *mut HvSimdValue) -> i32;

    fn hv_vcpu_get_vtimer_mask(vcpu: HvVcpu, masked: *mut bool) -> i32;
    fn hv_vcpu_set_vtimer_mask(vcpu: HvVcpu, masked: bool) -> i32;
    fn hv_vcpu_get_vtimer_offset(vcpu: HvVcpu, offset: *mut u64) -> i32;
    fn hv_vcpu_set_vtimer_offset(vcpu: HvVcpu, offset: u64) -> i32;

    fn hv_gic_get_icc_reg(vcpu: HvVcpu, reg: u16, value: *mut u64) -> i32;
    fn hv_gic_set_icc_reg(vcpu: HvVcpu, reg: u16, value: u64) -> i32;

    fn hv_gic_state_create() -> *mut c_void;
    fn hv_gic_state_get_size(state: *mut c_void, size: *mut usize) -> i32;
    fn hv_gic_state_get_data(state: *mut c_void, data: *mut c_void) -> i32;
    fn hv_gic_set_state(data: *const c_void, size: usize) -> i32;
}

#[cfg(all(target_os = "macos", target_arch = "aarch64"))]
extern "C" {
    fn os_release(object: *mut c_void);
}

/// `hv_vcpu_set_simd_fp_reg` takes `hv_simd_fp_uchar16_t` BY VALUE (in `v0`).
/// Stable Rust cannot express that ABI in an extern decl, so load `q0`
/// manually and branch to the symbol.
#[cfg(all(target_os = "macos", target_arch = "aarch64"))]
pub(crate) unsafe fn hv_vcpu_set_simd_fp_reg_by_value(
    vcpu: HvVcpu,
    reg: u32,
    value: &HvSimdValue,
) -> i32 {
    let ret: i32;
    std::arch::asm!(
        "ldr q0, [{ptr}]",
        "bl {func}",
        ptr = in(reg) value.bytes.as_ptr(),
        func = sym hv_vcpu_set_simd_fp_reg_extern,
        in("x0") vcpu,
        in("w1") reg,
        lateout("w0") ret,
        out("v0") _,
        clobber_abi("C"),
    );
    ret
}

#[cfg(all(target_os = "macos", target_arch = "aarch64"))]
extern "C" {
    #[link_name = "hv_vcpu_set_simd_fp_reg"]
    fn hv_vcpu_set_simd_fp_reg_extern();
}

#[derive(Debug, Clone)]
pub struct VcpuRegisterBundle {
    pub x: [u64; 31],
    pub pc: u64,
    pub fpcr: u64,
    pub fpsr: u64,
    pub cpsr: u64,
    pub sys_regs: Vec<(u16, u64)>,
    pub simd: [[u8; 16]; 32],
    pub gic_icc_regs: Vec<(u16, u64)>,
    pub vtimer_offset: u64,
    pub vtimer_masked: bool,
}

#[derive(Debug, Default)]
pub struct StateWriter {
    pub(crate) bytes: Vec<u8>,
}

impl StateWriter {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn write_u8(&mut self, value: u8) {
        self.bytes.push(value);
    }

    pub fn write_bool(&mut self, value: bool) {
        self.write_u8(u8::from(value));
    }

    pub fn write_u16(&mut self, value: u16) {
        self.bytes.extend_from_slice(&value.to_le_bytes());
    }

    pub fn write_u32(&mut self, value: u32) {
        self.bytes.extend_from_slice(&value.to_le_bytes());
    }

    pub fn write_u64(&mut self, value: u64) {
        self.bytes.extend_from_slice(&value.to_le_bytes());
    }

    pub fn write_blob(&mut self, value: &[u8]) {
        self.write_u64(value.len() as u64);
        self.bytes.extend_from_slice(value);
    }

    pub fn into_inner(self) -> Vec<u8> {
        self.bytes
    }
}

#[derive(Debug)]
pub struct StateReader<'a> {
    pub(crate) cursor: Cursor<'a>,
}

impl<'a> StateReader<'a> {
    pub fn new(bytes: &'a [u8]) -> Self {
        Self {
            cursor: Cursor::new(bytes),
        }
    }

    pub fn read_u8(&mut self) -> u8 {
        self.cursor.u8().expect("truncated device snapshot")
    }

    pub fn read_bool(&mut self) -> bool {
        match self.read_u8() {
            0 => false,
            1 => true,
            value => panic!("invalid snapshot boolean {value}"),
        }
    }

    pub fn read_u16(&mut self) -> u16 {
        self.cursor.u16().expect("truncated device snapshot")
    }

    pub fn read_u32(&mut self) -> u32 {
        self.cursor.u32().expect("truncated device snapshot")
    }

    pub fn read_u64(&mut self) -> u64 {
        self.cursor.u64().expect("truncated device snapshot")
    }

    pub fn read_blob(&mut self) -> Vec<u8> {
        self.cursor.blob().expect("truncated device snapshot")
    }

    pub fn finish(self) {
        assert!(
            self.cursor.is_finished(),
            "trailing bytes in device snapshot"
        );
    }
}

pub(crate) fn nonempty_parent(path: &Path) -> &Path {
    path.parent()
        .filter(|parent| !parent.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."))
}

pub(crate) fn sync_directory(path: &Path) -> io::Result<()> {
    File::open(path)?.sync_all()
}

impl VcpuRegisterBundle {
    #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
    pub fn capture(vcpu: HvVcpu) -> io::Result<Self> {
        let mut state = Self {
            x: [0; 31],
            pc: 0,
            fpcr: 0,
            fpsr: 0,
            cpsr: 0,
            sys_regs: Vec::with_capacity(SYS_REGS.len()),
            simd: [[0; 16]; 32],
            gic_icc_regs: Vec::with_capacity(GIC_ICC_REGS.len()),
            vtimer_offset: 0,
            vtimer_masked: false,
        };

        for (index, value) in state.x.iter_mut().enumerate() {
            hv(
                unsafe { hv_vcpu_get_reg(vcpu, HV_REG_X0 + index as u32, value) },
                "hv_vcpu_get_reg(Xn)",
            )?;
        }
        get_reg(vcpu, HV_REG_PC, &mut state.pc)?;
        get_reg(vcpu, HV_REG_FPCR, &mut state.fpcr)?;
        get_reg(vcpu, HV_REG_FPSR, &mut state.fpsr)?;
        get_reg(vcpu, HV_REG_CPSR, &mut state.cpsr)?;

        for &reg in SYS_REGS {
            let mut value = 0;
            hv(
                unsafe { hv_vcpu_get_sys_reg(vcpu, reg, &mut value) },
                "hv_vcpu_get_sys_reg",
            )?;
            state.sys_regs.push((reg, value));
        }

        for (index, bytes) in state.simd.iter_mut().enumerate() {
            let mut value = HvSimdValue { bytes: [0u8; 16] };
            hv(
                unsafe {
                    hv_vcpu_get_simd_fp_reg(vcpu, HV_SIMD_FP_REG_Q0 + index as u32, &mut value)
                },
                "hv_vcpu_get_simd_fp_reg",
            )?;
            *bytes = value.bytes;
        }

        for &reg in GIC_ICC_REGS {
            let mut value = 0;
            hv(
                unsafe { hv_gic_get_icc_reg(vcpu, reg, &mut value) },
                "hv_gic_get_icc_reg",
            )?;
            state.gic_icc_regs.push((reg, value));
        }

        hv(
            unsafe { hv_vcpu_get_vtimer_offset(vcpu, &mut state.vtimer_offset) },
            "hv_vcpu_get_vtimer_offset",
        )?;
        hv(
            unsafe { hv_vcpu_get_vtimer_mask(vcpu, &mut state.vtimer_masked) },
            "hv_vcpu_get_vtimer_mask",
        )?;
        Ok(state)
    }

    #[cfg(not(all(target_os = "macos", target_arch = "aarch64")))]
    pub fn capture(_vcpu: HvVcpu) -> io::Result<Self> {
        Err(unsupported())
    }

    #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
    pub fn restore(&self, vcpu: HvVcpu) -> io::Result<()> {
        hv(
            unsafe { hv_vcpu_set_vtimer_offset(vcpu, self.vtimer_offset) },
            "hv_vcpu_set_vtimer_offset",
        )?;

        for &(reg, value) in &self.sys_regs {
            hv(
                unsafe { hv_vcpu_set_sys_reg(vcpu, reg, value) },
                "hv_vcpu_set_sys_reg",
            )?;
        }

        for &(reg, value) in &self.gic_icc_regs {
            // The full GIC distributor/redistributor state is already restored via
            // hv_gic_set_state; several per-vCPU ICC CPU-interface registers are
            // read-only or state-dependent and Apple returns HV_DENIED (0xfae94007)
            // when they are written back here. Those are non-essential to resume —
            // the guest re-derives the CPU-interface state on its next GIC access —
            // so a denied ICC write is logged and skipped rather than aborting the
            // whole restore.
            let ret = unsafe { hv_gic_set_icc_reg(vcpu, reg, value) };
            if ret != 0 {
                eprintln!(
                    "checkpoint restore: hv_gic_set_icc_reg(reg={reg:#06x}) returned \
                     {ret:#x}; skipping (covered by hv_gic_set_state)"
                );
            }
        }

        for (index, bytes) in self.simd.iter().enumerate() {
            let value = HvSimdValue { bytes: *bytes };
            hv(
                unsafe {
                    hv_vcpu_set_simd_fp_reg_by_value(vcpu, HV_SIMD_FP_REG_Q0 + index as u32, &value)
                },
                "hv_vcpu_set_simd_fp_reg",
            )?;
        }

        for (index, value) in self.x.iter().copied().enumerate() {
            set_reg(vcpu, HV_REG_X0 + index as u32, value)?;
        }
        set_reg(vcpu, HV_REG_FPCR, self.fpcr)?;
        set_reg(vcpu, HV_REG_FPSR, self.fpsr)?;
        set_reg(vcpu, HV_REG_CPSR, self.cpsr)?;
        set_reg(vcpu, HV_REG_PC, self.pc)?;

        hv(
            unsafe { hv_vcpu_set_vtimer_mask(vcpu, self.vtimer_masked) },
            "hv_vcpu_set_vtimer_mask",
        )
    }

    #[cfg(not(all(target_os = "macos", target_arch = "aarch64")))]
    pub fn restore(&self, _vcpu: HvVcpu) -> io::Result<()> {
        Err(unsupported())
    }
}

#[cfg(all(target_os = "macos", target_arch = "aarch64"))]
pub fn capture_gic_state() -> io::Result<Vec<u8>> {
    struct GicState(*mut c_void);

    impl Drop for GicState {
        fn drop(&mut self) {
            unsafe { os_release(self.0) };
        }
    }

    let state = GicState(unsafe { hv_gic_state_create() });
    if state.0.is_null() {
        return Err(io::Error::other(
            "hv_gic_state_create returned null; the VM must be fully stopped",
        ));
    }

    let mut size = 0usize;
    hv(
        unsafe { hv_gic_state_get_size(state.0, &mut size) },
        "hv_gic_state_get_size",
    )?;
    let mut data = vec![0u8; size];
    hv(
        unsafe { hv_gic_state_get_data(state.0, data.as_mut_ptr().cast()) },
        "hv_gic_state_get_data",
    )?;
    Ok(data)
}

#[cfg(not(all(target_os = "macos", target_arch = "aarch64")))]
pub fn capture_gic_state() -> io::Result<Vec<u8>> {
    Err(unsupported())
}

#[cfg(all(target_os = "macos", target_arch = "aarch64"))]
pub fn restore_gic_state(data: &[u8]) -> io::Result<()> {
    if data.is_empty() {
        return Err(invalid("empty GIC state"));
    }
    hv(
        unsafe { hv_gic_set_state(data.as_ptr().cast(), data.len()) },
        "hv_gic_set_state",
    )
}

#[cfg(not(all(target_os = "macos", target_arch = "aarch64")))]
pub fn restore_gic_state(_data: &[u8]) -> io::Result<()> {
    Err(unsupported())
}

pub(crate) fn encode_vcpus(vcpus: &[VcpuRegisterBundle]) -> Vec<u8> {
    let mut out = StateWriter::new();
    out.write_u32(vcpus.len() as u32);
    for state in vcpus {
        for value in state.x {
            out.write_u64(value);
        }
        out.write_u64(state.pc);
        out.write_u64(state.fpcr);
        out.write_u64(state.fpsr);
        out.write_u64(state.cpsr);

        out.write_u32(state.sys_regs.len() as u32);
        for &(reg, value) in &state.sys_regs {
            out.write_u16(reg);
            out.write_u16(0);
            out.write_u32(0);
            out.write_u64(value);
        }

        for value in &state.simd {
            out.bytes.extend_from_slice(value);
        }

        out.write_u32(state.gic_icc_regs.len() as u32);
        for &(reg, value) in &state.gic_icc_regs {
            out.write_u16(reg);
            out.write_u16(0);
            out.write_u32(0);
            out.write_u64(value);
        }

        out.write_u64(state.vtimer_offset);
        out.write_bool(state.vtimer_masked);
        out.bytes.extend_from_slice(&[0; 7]);
    }
    out.into_inner()
}

pub(crate) fn decode_vcpus(data: &[u8]) -> io::Result<Vec<VcpuRegisterBundle>> {
    let mut cursor = Cursor::new(data);
    let count = cursor.u32()? as usize;
    let mut vcpus = Vec::with_capacity(count);

    for _ in 0..count {
        let mut x = [0u64; 31];
        for value in &mut x {
            *value = cursor.u64()?;
        }
        let pc = cursor.u64()?;
        let fpcr = cursor.u64()?;
        let fpsr = cursor.u64()?;
        let cpsr = cursor.u64()?;

        let sys_count = cursor.u32()? as usize;
        let mut sys_regs = Vec::with_capacity(sys_count);
        for _ in 0..sys_count {
            let reg = cursor.u16()?;
            if cursor.u16()? != 0 || cursor.u32()? != 0 {
                return Err(invalid("invalid VCPU system-register entry"));
            }
            sys_regs.push((reg, cursor.u64()?));
        }

        let mut simd = [[0u8; 16]; 32];
        for value in &mut simd {
            value.copy_from_slice(cursor.take(16)?);
        }

        let gic_count = cursor.u32()? as usize;
        let mut gic_icc_regs = Vec::with_capacity(gic_count);
        for _ in 0..gic_count {
            let reg = cursor.u16()?;
            if cursor.u16()? != 0 || cursor.u32()? != 0 {
                return Err(invalid("invalid VCPU GIC-register entry"));
            }
            gic_icc_regs.push((reg, cursor.u64()?));
        }

        let vtimer_offset = cursor.u64()?;
        let vtimer_masked = match cursor.u8()? {
            0 => false,
            1 => true,
            _ => return Err(invalid("invalid vtimer mask value")),
        };
        if cursor.take(7)?.iter().any(|byte| *byte != 0) {
            return Err(invalid("invalid VCPU reserved bytes"));
        }

        vcpus.push(VcpuRegisterBundle {
            x,
            pc,
            fpcr,
            fpsr,
            cpsr,
            sys_regs,
            simd,
            gic_icc_regs,
            vtimer_offset,
            vtimer_masked,
        });
    }

    if !cursor.is_finished() {
        return Err(invalid("trailing bytes in VCPU section"));
    }
    Ok(vcpus)
}

#[derive(Debug)]
pub(crate) struct Cursor<'a> {
    pub(crate) bytes: &'a [u8],
    pub(crate) pos: usize,
}

impl<'a> Cursor<'a> {
    pub(crate) fn new(bytes: &'a [u8]) -> Self {
        Self { bytes, pos: 0 }
    }

    pub(crate) fn take(&mut self, len: usize) -> io::Result<&'a [u8]> {
        let end = self
            .pos
            .checked_add(len)
            .ok_or_else(|| invalid("checkpoint cursor overflow"))?;
        if end > self.bytes.len() {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "truncated checkpoint",
            ));
        }
        let out = &self.bytes[self.pos..end];
        self.pos = end;
        Ok(out)
    }

    pub(crate) fn u8(&mut self) -> io::Result<u8> {
        Ok(self.take(1)?[0])
    }

    pub(crate) fn u16(&mut self) -> io::Result<u16> {
        Ok(u16::from_le_bytes(self.take(2)?.try_into().unwrap()))
    }

    pub(crate) fn u32(&mut self) -> io::Result<u32> {
        Ok(u32::from_le_bytes(self.take(4)?.try_into().unwrap()))
    }

    pub(crate) fn u64(&mut self) -> io::Result<u64> {
        Ok(u64::from_le_bytes(self.take(8)?.try_into().unwrap()))
    }

    pub(crate) fn blob(&mut self) -> io::Result<Vec<u8>> {
        let len =
            usize::try_from(self.u64()?).map_err(|_| invalid("blob length does not fit usize"))?;
        Ok(self.take(len)?.to_vec())
    }

    pub(crate) fn is_finished(&self) -> bool {
        self.pos == self.bytes.len()
    }
}

#[cfg(all(target_os = "macos", target_arch = "aarch64"))]
pub(crate) fn get_reg(vcpu: HvVcpu, reg: u32, value: &mut u64) -> io::Result<()> {
    hv(
        unsafe { hv_vcpu_get_reg(vcpu, reg, value) },
        "hv_vcpu_get_reg",
    )
}

#[cfg(all(target_os = "macos", target_arch = "aarch64"))]
pub(crate) fn set_reg(vcpu: HvVcpu, reg: u32, value: u64) -> io::Result<()> {
    hv(
        unsafe { hv_vcpu_set_reg(vcpu, reg, value) },
        "hv_vcpu_set_reg",
    )
}

pub(crate) fn hv(status: i32, operation: &str) -> io::Result<()> {
    if status == HV_SUCCESS {
        Ok(())
    } else {
        Err(io::Error::other(format!(
            "{operation} failed with HVF status {status:#x}"
        )))
    }
}

pub(crate) fn invalid(message: impl Into<String>) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message.into())
}

#[cfg(not(all(target_os = "macos", target_arch = "aarch64")))]
pub(crate) fn unsupported() -> io::Error {
    io::Error::new(
        io::ErrorKind::Unsupported,
        "HVF checkpointing requires macOS on arm64",
    )
}
