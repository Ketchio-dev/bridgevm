//! One SMCCC TRNG dispatch shared by the primary and secondary run loops.
//!
//! A single entry point keeps the two loops from diverging: the protocol
//! lives in `bridgevm_hvf::smccc_trng` and the entropy comes from the host
//! CSPRNG in `bridgevm_hvf::host_entropy`.

use bridgevm_hvf::host_entropy::HostEntropy;
use bridgevm_hvf::smccc_trng;

use crate::hvf_abi::{hv_vcpu_get_reg, hv_vcpu_set_reg, HV_REG_X0};

/// Serve a TRNG call if `function_id` is one, writing X0..=X3.
///
/// Returns `false` when the function is not part of the TRNG range, leaving
/// the caller's existing dispatch untouched.
///
/// # Safety
///
/// `vcpu` must be a live vCPU owned by the calling thread.
pub(crate) unsafe fn handle_trng_hvc(vcpu: u64, function_id: u64) -> bool {
    let mut x1 = 0u64;
    // X1 carries the requested bit count for RND32/RND64 and the queried
    // function ID for TRNG_FEATURES, so it must be read before dispatching.
    hv_vcpu_get_reg(vcpu, HV_REG_X0 + 1, &mut x1);

    let Some(ret) = smccc_trng::handle_call(function_id, x1, &mut HostEntropy::new()) else {
        return false;
    };

    hv_vcpu_set_reg(vcpu, HV_REG_X0, ret.x0);
    hv_vcpu_set_reg(vcpu, HV_REG_X0 + 1, ret.x1);
    hv_vcpu_set_reg(vcpu, HV_REG_X0 + 2, ret.x2);
    hv_vcpu_set_reg(vcpu, HV_REG_X0 + 3, ret.x3);
    true
}
