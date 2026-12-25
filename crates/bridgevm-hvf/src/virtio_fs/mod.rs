//! virtio-fs (virtio 1.2, 5.11): a Mac folder that Linux mounts with its own
//! driver. Read-only for now. The FUSE requests are answered in [`server`], on a
//! thread of their own ([`worker`]).

mod server;
mod snapshot;
#[cfg(test)]
mod tests;
mod worker;

pub use worker::ANSWER_READY_HOOK;

use crate::fwcfg::GuestMemoryMut;
use crate::guest_memory::append_guest_bytes_bounded;
use crate::msix::{MsixMessage, MsixTable};
use crate::pcie::{
    VIRTIO_FS_MSIX_PBA_OFFSET, VIRTIO_FS_MSIX_TABLE_OFFSET, VIRTIO_FS_MSIX_VECTOR_COUNT,
};
use crate::platform_virt::{MmioOp, MmioOutcome};
use crate::virtio_pci::*;
use std::io;
use std::path::PathBuf;
use std::time::{Duration, Instant};
use worker::{Request, Worker};

use crate::virtio_queue::{
    descriptor_chain_into, pending_entries, read_avail_idx, read_u16_at, write_used, Descriptor,
    DESC_F_WRITE,
};

const TAG: &[u8] = b"bridgevm";
const TAG_LEN: usize = 36;
/// The high-priority queue (only FORGET) and one request queue.
const QUEUE_COUNT: usize = 2;
/// A request this server answers with more than an error is far smaller.
const MAX_REQUEST: usize = 128 * 1024;
const DRIVER_OK: u32 = 4;
/// Requests the thread may hold, each with an answer of at most 1 MiB. The rest
/// wait in Linux's queue.
const MAX_UNDER_WAY: usize = 64;
/// How long a suspend waits for the folder.
const SUSPEND_WAIT: Duration = Duration::from_secs(5);

/// How systemd, in Linux, mounts the folder at each start: a line for its fstab
/// that it reads from the machine (systemd.system-credentials(7)). So the user
/// types nothing, nothing is written in Linux, and it ends with the setting.
pub const MOUNT_BY_SYSTEMD: &str = "io.systemd.credential:fstab.extra=\
    bridgevm /media/Mac virtiofs ro,nosuid,nodev,nofail,x-gvfs-show 0 0";

#[derive(Debug)]
struct Device {
    pci: VirtioPciState<(), QUEUE_COUNT>,
    worker: Worker,
    resets: u64,
    under_way: usize,
    /// Linux's queues may hold more than was taken; it does not say so again.
    left: bool,
}

#[derive(Debug)]
pub struct VirtioPciFs {
    device: Device,
    msix: MsixTable,
    /// The thread's part of a snapshot, from [`Self::finish_requests`].
    folder_state: Vec<u8>,
}

impl VirtioPciFs {
    pub fn new(folder: PathBuf) -> Self {
        Self {
            device: Device {
                pci: VirtioPciState::new(),
                worker: Worker::start(folder),
                resets: 0,
                under_way: 0,
                left: false,
            },
            msix: MsixTable::new(VIRTIO_FS_MSIX_VECTOR_COUNT),
            folder_state: Vec::new(),
        }
    }

    pub fn reset_runtime_state(&mut self) {
        self.device.reset_device();
        self.msix = MsixTable::new(VIRTIO_FS_MSIX_VECTOR_COUNT);
    }

    pub fn access(&mut self, offset: u64, op: MmioOp, mem: &mut dyn GuestMemoryMut) -> MmioOutcome {
        self.device.pci_access(offset, op, mem)
    }

    /// Give Linux the answers that are ready.
    pub fn poll(&mut self, mem: &mut dyn GuestMemoryMut) -> bool {
        self.device.finish(mem)
    }

    /// Before a suspend: answer what is under way, and note what is open.
    pub fn finish_requests(&mut self, mem: &mut dyn GuestMemoryMut) -> io::Result<()> {
        let until = Instant::now() + SUSPEND_WAIT;
        // Without taking more, whatever waits in the queue.
        while self.device.under_way > 0 {
            if Instant::now() >= until {
                return Err(io::Error::other("the shared folder does not answer"));
            }
            self.device.give_answers(mem);
            std::thread::sleep(Duration::from_millis(1));
        }
        self.folder_state = self.device.worker.save(SUSPEND_WAIT)?;
        Ok(())
    }

    pub fn msix_bar_access(&mut self, offset: u64, op: MmioOp) -> MmioOutcome {
        msix_bar_access(
            &mut self.msix,
            VIRTIO_FS_MSIX_TABLE_OFFSET,
            VIRTIO_FS_MSIX_PBA_OFFSET,
            offset,
            op,
        )
    }

    pub fn drain_pending_msix_into(
        &mut self,
        function_enabled: bool,
        function_masked: bool,
        out: &mut Vec<MsixMessage>,
    ) {
        self.device
            .drain_msix_into(&mut self.msix, function_enabled, function_masked, out);
    }
}

impl VirtioPciDevice<(), QUEUE_COUNT> for Device {
    const DEVICE_ID: u32 = 26;
    const QUEUE_MAX: u16 = 128;

    fn pci(&self) -> &VirtioPciState<(), QUEUE_COUNT> {
        &self.pci
    }

    fn pci_mut(&mut self) -> &mut VirtioPciState<(), QUEUE_COUNT> {
        &mut self.pci
    }

    fn offered_features_word(&self, select: u32) -> u32 {
        if select == 1 {
            VIRTIO_F_VERSION_1
        } else {
            0
        }
    }

    fn reset_device(&mut self) {
        self.pci.reset();
        // What the thread still answers is dropped, and the next driver's INIT
        // starts it over.
        self.resets += 1;
    }

    fn notify(&mut self, queue_index: u16, mem: &mut dyn GuestMemoryMut) {
        if self.pci.status & DRIVER_OK != 0 && usize::from(queue_index) < QUEUE_COUNT {
            self.serve(usize::from(queue_index), mem);
        }
    }

    fn config_read(&self, offset: u64, size: u8) -> u64 {
        let mut config = [0u8; TAG_LEN + 4];
        config[..TAG.len()].copy_from_slice(TAG);
        config[TAG_LEN..].copy_from_slice(&1u32.to_le_bytes());
        read_le_from_bytes(&config, offset, size).unwrap_or(0)
    }
}

impl Device {
    /// Take what Linux asks for, up to `MAX_UNDER_WAY`.
    fn serve(&mut self, index: usize, mem: &mut dyn GuestMemoryMut) {
        let queue = self.pci.queues[index];
        if !queue.ready {
            return;
        }
        // The firmware has its own driver for this device, and leaves the size alone.
        let size = queue.effective_size(Self::QUEUE_MAX);
        let Some(avail) = read_avail_idx(mem, queue.driver) else {
            return;
        };
        for _ in 0..pending_entries(queue.last_avail_idx, avail, size) {
            let last = self.pci.queues[index].last_avail_idx;
            let ring = 4 + u64::from(last % size) * 2;
            if self.under_way >= MAX_UNDER_WAY {
                self.left = true;
                break;
            }
            let Some(head) = read_u16_at(mem, queue.driver, ring) else {
                break;
            };
            self.pci.queues[index].last_avail_idx = last.wrapping_add(1);
            let mut chain = Vec::new();
            if !descriptor_chain_into(mem, queue.desc, size, head, &mut chain) {
                write_used(mem, queue.device, size, head, 0);
                self.pci.mark_queue_interrupt(index);
                continue;
            }
            let mut bytes = Vec::new();
            read_request(mem, &chain, &mut bytes);
            let writable = chain.iter().filter(|desc| desc.flags & DESC_F_WRITE != 0);
            let room = writable.map(|desc| desc.len as usize).sum();
            self.under_way += 1;
            let request = Request {
                resets: self.resets,
                queue: index,
                head,
                chain,
                bytes,
            };
            self.worker.ask(request, room);
        }
    }

    fn give_answers(&mut self, mem: &mut dyn GuestMemoryMut) -> bool {
        let mut gave = false;
        for (request, reply) in self.worker.take_answers() {
            self.under_way -= 1;
            if request.resets != self.resets {
                continue;
            }
            let written = reply.map_or(0, |reply| write_reply(mem, &request.chain, &reply));
            let queue = self.pci.queues[request.queue];
            let size = queue.effective_size(Self::QUEUE_MAX);
            write_used(mem, queue.device, size, request.head, written);
            self.pci.mark_queue_interrupt(request.queue);
            gave = true;
        }
        gave
    }

    fn finish(&mut self, mem: &mut dyn GuestMemoryMut) -> bool {
        let gave = self.give_answers(mem);
        if self.under_way < MAX_UNDER_WAY && std::mem::take(&mut self.left) {
            for index in 0..QUEUE_COUNT {
                self.notify(index as u16, mem);
            }
        }
        gave
    }
}

/// The readable part; a request over the limit keeps its header, which is
/// enough to refuse it.
fn read_request(mem: &dyn GuestMemoryMut, chain: &[Descriptor], out: &mut Vec<u8>) {
    out.clear();
    for desc in chain.iter().filter(|desc| desc.flags & DESC_F_WRITE == 0) {
        if !append_guest_bytes_bounded(mem, desc.addr, desc.len as usize, MAX_REQUEST, out) {
            break;
        }
    }
}

fn write_reply(mem: &mut dyn GuestMemoryMut, chain: &[Descriptor], reply: &[u8]) -> u32 {
    let mut rest = reply;
    for desc in chain.iter().filter(|desc| desc.flags & DESC_F_WRITE != 0) {
        let (now, later) = rest.split_at(rest.len().min(desc.len as usize));
        if !now.is_empty() && !mem.write_bytes(desc.addr, now) {
            break;
        }
        rest = later;
    }
    (reply.len() - rest.len()) as u32
}
