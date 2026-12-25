//! virtio_console, decomposed by responsibility.
#[macro_use]
#[cfg(test)]
mod tests;

mod agent_data_path;
mod agent_inbound;
mod clipboard_port;
mod control_message;
mod control_plane;
mod device_state;
mod notify;
mod pci_transport;
mod poll;
mod protocol;
pub(crate) mod snapshot;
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
pub(crate) use agent_inbound::notify_inbound;
pub use agent_inbound::{AGENT_INBOUND_HOOK, AGENT_PORT_CLOSED, MAX_HOST_INBOUND_LEN};
pub(crate) use control_plane::*;
pub use device_state::*;
pub use pci_transport::*;
pub use protocol::*;
pub(crate) use virtqueue::*;
