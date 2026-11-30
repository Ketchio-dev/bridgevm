//! virtio-gpu device model, decomposed by responsibility: wire protocol,
//! register planes, queues, command families, presentation and diagnostics.
#[cfg(test)]
mod tests;

mod async_present;
#[cfg(test)]
mod backing_copy;
mod backing_copy_cursor;
mod bytes;
mod command;
mod compositor;
mod compositor_2d;
mod compositor_bgr;
mod config_space;
mod cursor;
mod cursor_file;
mod descriptor_chain_trace;
mod device;
pub(crate) mod display;

/// The display refresh the EDID advertises: `BRIDGEVM_DISPLAY_REFRESH_HZ`, the Mac screen's.
pub fn display_refresh_hz() -> u32 {
    display::refresh_hz_from_value(std::env::var("BRIDGEVM_DISPLAY_REFRESH_HZ").ok().as_deref())
}
mod fb_sink;
mod fb_sink_header;
mod fb_sink_write;
mod fence;
pub(crate) mod interrupt;
mod parked_chains;
mod pci_device;
mod protocol;
mod queue_pending;
mod queue_wake;
mod resource;
mod scanout;
mod scanout_3d;
mod scanout_async;
mod scanout_async_apply;
mod scanout_blit;
mod scanout_publish;
mod scanout_readback;
mod snapshot;
mod trace;
mod trace_clock;
mod trace_fields;
mod unlocked_copy;
mod vblank;
mod vblank_wake_state;
mod venus_start_trace;
mod virtqueue;

use crate::virtio_pci::*;
use crate::virtio_queue::address::read_avail_idx;
use crate::virtio_queue::address::read_u16_at as read_u16;
use crate::virtio_queue::address::write_used;
use crate::virtio_queue::address::Descriptor;
use crate::virtio_queue::address::{DESC_F_NEXT, DESC_F_WRITE, DESC_SIZE};
pub(crate) use async_present::*;
pub(crate) use bytes::*;
pub(crate) use compositor::*;
pub(crate) use cursor::{CursorState, GuestCursor};
pub use device::*;
pub(crate) use fb_sink::*;
pub(crate) use fence::*;
pub use pci_device::*;
pub(crate) use protocol::*;
pub use queue_wake::VirtioGpuQueueWake;
pub(crate) use resource::*;
pub use scanout::*;
pub(crate) use scanout_3d::*;
pub(crate) use trace::*;
pub(crate) use trace_fields::*;
use unlocked_copy::CopyState;
pub use unlocked_copy::GpuCopy;
use vblank::PendingVblankResponse;
pub use vblank_wake_state::*;
pub(crate) use venus_start_trace::*;
pub(crate) use virtqueue::*;
