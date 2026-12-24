//! virtio_net, decomposed by responsibility.
#[cfg(test)]
mod tests;

mod backend;
mod datapath;
mod device_state;
mod pci_transport;
mod protocol;
mod rx_delivery;
mod snapshot;
mod transport_regs;
mod tx_gather;
mod virtqueue;

use crate::virtio_pci::*;
use crate::virtio_queue::descriptor_chain_into;
use crate::virtio_queue::read_avail_idx;
use crate::virtio_queue::read_u16_at as read_u16;
use crate::virtio_queue::write_used;
use crate::virtio_queue::Descriptor;
use crate::virtio_queue::DESC_F_WRITE;
#[cfg(test)]
use crate::virtio_queue::{DESC_F_NEXT, DESC_SIZE};
pub use backend::*;
pub use device_state::*;
pub use pci_transport::*;
pub(crate) use protocol::*;
