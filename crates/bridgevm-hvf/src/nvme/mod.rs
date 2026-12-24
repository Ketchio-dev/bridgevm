//! NVMe 1.4 controller model, decomposed by responsibility: wire protocol,
//! BAR registers, queues, admin command families, the I/O data path,
//! namespaces and their backing store, and diagnostics.
mod admin;
mod configuration;
mod controller;
mod dataset_management;
mod disc;
mod disk;
mod disk_full;
mod doorbell;
mod features;
mod flush_mode;
mod flush_worker;
mod identify;
mod interrupts;
mod io;
mod io_queues;
mod io_worker;
mod io_write;
mod iso_volume;
mod log_page;
mod namespace;
mod protocol;
mod prp;
mod punch_order;
mod queue;
mod registers;
mod snapshot;
mod trace;
mod unlocked_io;

#[cfg(test)]
mod tests;

pub use admin::*;
pub use controller::*;
pub use dataset_management::dsm_record;
pub(crate) use dataset_management::{fs_block_size, punch_hole};
pub(crate) use disc::*;
pub(crate) use disk::*;
pub use disk_full::DiskFull;
pub(crate) use disk_full::{host_failure, transfer_failure};
pub use flush_mode::host_sync_label;
pub(crate) use flush_worker::FlushWorker;
pub use flush_worker::FLUSH_DONE_HOOK;
pub(crate) use identify::*;
pub use interrupts::*;
pub use io_worker::{NvmeIoWorker, NVME_IO_WAIT};
pub use namespace::*;
pub use protocol::*;
pub(crate) use prp::*;
pub use queue::*;
pub use registers::*;
pub use trace::*;
pub use unlocked_io::NvmeIo;
