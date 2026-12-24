//! One vCPU's NVMe transfer threads. Under host disk load a raw-file `pread`
//! or `pwrite` takes up to about 1 s, and while the doorbell vCPU ran it
//! itself (unlocked_io.rs) that vCPU would be out of the guest, so an interrupt
//! routed to it (such as the HDA MSI) would wait for the transfer and the
//! guest would clear its status late, repeating stale audio.
//!
//! The vCPU hands its transfers to its own worker and waits at most
//! [`NVME_IO_WAIT`], spinning briefly first. Transfers that finish in time
//! complete on the vCPU: its second hold posts them. Others stay with
//! the worker and the vCPU returns to the guest; the worker publishes their
//! results to the flush worker's `finished` list and calls `FLUSH_DONE_HOOK`,
//! whose vCPU drain posts them under the lock, as for an async FLUSH. Either
//! way they stay counted in flight, with their CQ slots held, until a drain
//! takes them, so every reset, shutdown and queue-deletion wait covers them.
//!
//! One thread runs them all while each is done before the next comes. When a
//! slow one still runs, the next goes to another thread, up to [`THREADS`]: a
//! stalled write or a long TRIM does not hold back the reads after it. NVMe
//! orders no commands in flight together; the one order needed here, a WRITE
//! after an earlier punch under it, the WRITE waits for itself
//! (punch_order.rs). It waits only for commands fetched before it, and so do
//! the batches queued behind it, so the threads never wait in a circle.
//!
//! Each thread owns a view of guest RAM. The VMM declares each worker after
//! the RAM backing, so dropping it, which joins the threads once they have run
//! the batches they were given, comes before the RAM is unmapped.

use std::sync::atomic::{AtomicU8, AtomicUsize, Ordering::SeqCst};
use std::sync::mpsc::{channel, Receiver, SendError, Sender, TryRecvError};
use std::sync::{Arc, Condvar, Mutex, PoisonError};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use super::flush_worker::{lock, FLUSH_DONE_HOOK};
use super::unlocked_io::NvmeIo;
use crate::fwcfg::GuestMemoryMut;

/// How long a doorbell vCPU waits for its transfers before it returns to the
/// guest: a tenth of the 10 ms period of Windows' HDA buffer entries.
pub const NVME_IO_WAIT: Duration = Duration::from_millis(1);

/// The vCPU spins this long for its transfers before it parks, and the worker
/// for its next batch: a 4 KiB transfer from the host page cache plus a thread
/// wakeup, so a quick transfer pays no wakeup on either side.
const SPIN: Duration = Duration::from_micros(100);

/// The most transfer threads one vCPU starts.
const THREADS: usize = 4;

const PENDING: u8 = 0;
const DONE: u8 = 1;
const DETACHED: u8 = 2;

/// Where one batch stands, shared by its vCPU and the worker.
#[derive(Default)]
struct Handoff {
    phase: AtomicU8,
    lock: Mutex<()>,
    done: Condvar,
}

impl Handoff {
    /// The worker published the batch. True when its vCPU had already gone
    /// back to the guest, so a drain must be asked for.
    fn finish(&self) -> bool {
        if self
            .phase
            .compare_exchange(PENDING, DONE, SeqCst, SeqCst)
            .is_err()
        {
            return true;
        }
        let _parked = lock(&self.lock);
        self.done.notify_one();
        false
    }

    /// Wait for the batch until `deadline`, spinning until `spin_until`. True
    /// when it was published in time.
    fn wait(&self, spin_until: Instant, deadline: Instant) -> bool {
        while Instant::now() < spin_until {
            if self.phase.load(SeqCst) == DONE {
                return true;
            }
            std::hint::spin_loop();
        }
        let mut parked = lock(&self.lock);
        while self.phase.load(SeqCst) == PENDING {
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                // Published meanwhile: then it is in time after all.
                return self
                    .phase
                    .compare_exchange(PENDING, DETACHED, SeqCst, SeqCst)
                    .is_err();
            }
            parked = self
                .done
                .wait_timeout(parked, left)
                .unwrap_or_else(PoisonError::into_inner)
                .0;
        }
        true
    }
}

struct Batch {
    io: NvmeIo,
    handoff: Arc<Handoff>,
}

type Memory = Arc<dyn Fn() -> Box<dyn GuestMemoryMut> + Send + Sync>;

/// One transfer thread and the batches it has not finished.
struct Lane {
    inbox: Sender<Batch>,
    unfinished: Arc<AtomicUsize>,
    thread: JoinHandle<()>,
}

/// One vCPU's transfer threads, the first started with its first batch.
pub struct NvmeIoWorker {
    name: String,
    memory: Memory,
    lanes: Vec<Lane>,
    /// [`THREADS`], or fewer once one could not start.
    max_lanes: usize,
}

impl NvmeIoWorker {
    /// `memory` runs on each worker thread and returns its view of the guest
    /// RAM the vCPU sees, which must stay mapped until the worker is dropped.
    pub fn new<M: GuestMemoryMut + 'static>(
        name: impl Into<String>,
        memory: impl Fn() -> M + Send + Sync + 'static,
    ) -> Self {
        Self {
            name: name.into(),
            memory: Arc::new(move || Box::new(memory())),
            lanes: Vec::new(),
            max_lanes: THREADS,
        }
    }

    /// Run `io`'s transfers on the worker and wait up to `wait` for them.
    /// True: they finished, and the caller's drain under the lock posts them
    /// now. False: the caller goes back to the guest; the worker publishes
    /// them later and calls `FLUSH_DONE_HOOK`. Without a worker thread (none
    /// could start) they run here, in `mem`.
    pub fn run(&mut self, io: NvmeIo, mem: &dyn GuestMemoryMut, wait: Duration) -> bool {
        let start = Instant::now();
        let handoff = Arc::new(Handoff::default());
        let batch = Batch {
            io,
            handoff: Arc::clone(&handoff),
        };
        let sent = match self.lane() {
            Some(lane) => {
                lane.unfinished.fetch_add(1, SeqCst);
                lane.inbox.send(batch)
            }
            None => Err(SendError(batch)),
        };
        if let Err(SendError(batch)) = sent {
            batch.io.run(mem);
            return true;
        }
        handoff.wait(start + SPIN.min(wait), start + wait)
    }

    /// The first idle thread, else a new one, else the least loaded.
    fn lane(&mut self) -> Option<&Lane> {
        let load = |lane: &Lane| lane.unfinished.load(SeqCst);
        if self.lanes.len() < self.max_lanes && self.lanes.iter().all(|lane| load(lane) > 0) {
            self.start();
        }
        self.lanes.iter().min_by_key(|lane| load(lane))
    }

    fn start(&mut self) {
        let (inbox, batches) = channel();
        let unfinished = Arc::new(AtomicUsize::new(0));
        let (memory, left) = (Arc::clone(&self.memory), Arc::clone(&unfinished));
        let spawned = std::thread::Builder::new()
            .name(self.name.clone())
            .spawn(move || serve(&*memory(), &batches, &left));
        match spawned {
            Ok(thread) => self.lanes.push(Lane {
                inbox,
                unfinished,
                thread,
            }),
            Err(error) => {
                self.max_lanes = self.lanes.len();
                eprintln!(
                    "nvme: {} thread {} not started: {error}",
                    self.name,
                    self.lanes.len() + 1
                );
            }
        }
    }
}

fn serve(mem: &dyn GuestMemoryMut, batches: &Receiver<Batch>, unfinished: &AtomicUsize) {
    while let Some(Batch { io, handoff }) = next(batches) {
        io.run(mem);
        // Before the vCPU hears of it, so its next batch finds this thread idle.
        unfinished.fetch_sub(1, SeqCst);
        if handoff.finish() {
            if let Some(hook) = FLUSH_DONE_HOOK.get() {
                hook();
            }
        }
    }
}

/// The next batch, after a short spin and then parked; `None` once the
/// worker's owner has let it go.
fn next(batches: &Receiver<Batch>) -> Option<Batch> {
    let spin_until = Instant::now() + SPIN;
    loop {
        match batches.try_recv() {
            Ok(batch) => return Some(batch),
            Err(TryRecvError::Disconnected) => return None,
            Err(TryRecvError::Empty) if Instant::now() < spin_until => std::hint::spin_loop(),
            Err(TryRecvError::Empty) => return batches.recv().ok(),
        }
    }
}

impl Drop for NvmeIoWorker {
    /// The threads run the batches they were given, then end.
    fn drop(&mut self) {
        for Lane { inbox, thread, .. } in self.lanes.drain(..) {
            drop(inbox);
            let _ = thread.join();
        }
    }
}
