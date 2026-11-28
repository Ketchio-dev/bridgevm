//! virtio-gpu 3D/virgl backend, decomposed by responsibility.
#[cfg(test)]
mod tests;

mod backend;
mod blob_host_mapping;
mod blob_resource;
mod blob_unmap;
mod capset;
mod command_dispatch;
mod context;
mod device;
mod fences;
mod local_resource_copy;
mod protocol;
pub(crate) mod resource_3d;
mod resource_create_3d;
mod resource_unref;
mod scanout_present;
mod scanout_types;
mod submit_3d;
pub(crate) mod trace;
mod venus_work_wake;

pub use backend::*;
pub use blob_resource::*;
pub use blob_unmap::*;
pub use device::*;
pub(crate) use local_resource_copy::*;
pub use protocol::*;
pub use scanout_types::*;
pub(crate) use trace::*;
pub(crate) use venus_work_wake::capset_wakes_vcpu;
pub use venus_work_wake::{VenusWorkWake, FENCE_DONE_HOOK};

// The mocks are test-only; gating the module keeps the per-item
// #[cfg(test)] attributes honest and keeps the re-export out of the lib build.
#[cfg(test)]
mod test_mocks;
#[cfg(test)]
pub use test_mocks::*;
