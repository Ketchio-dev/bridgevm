//! virtio_blk, decomposed by responsibility.
mod trace;
pub use trace::{VirtioBlockRequestTrace, RECENT_REQUEST_TRACE_LIMIT};
#[cfg(test)]
mod tests;

pub(crate) mod block_requests;
mod device_state;
pub(crate) mod legacy_transport;
mod media_backend;
mod mmio_regs;
mod notify;
mod pci_transport;
mod protocol;
pub(crate) mod snapshot;
mod virtqueue;

use crate::virtio_pci::*;
#[cfg(test)]
use crate::virtio_queue::DESC_F_NEXT;
use crate::virtio_queue::{descriptor_chain_into, Descriptor, DESC_F_WRITE, DESC_SIZE};
pub use device_state::*;
pub(crate) use media_backend::*;
pub use mmio_regs::*;
pub use pci_transport::*;
pub use protocol::*;
#[cfg(test)]
pub(crate) use virtqueue::*;
