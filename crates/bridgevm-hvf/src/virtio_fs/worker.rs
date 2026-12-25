//! The folder's own thread. A file can take long to answer (iCloud, a network
//! drive, a sleeping disk), and the VM must run on meanwhile.

use super::server::FolderServer;
use crate::virtio_queue::Descriptor;
use std::io;
use std::path::PathBuf;
use std::sync::mpsc::{channel, Receiver, Sender};
use std::sync::{Arc, Mutex, OnceLock, PoisonError};
use std::time::Duration;

/// Called once an answer is ready, so vCPU0 gives it to Linux now.
pub static ANSWER_READY_HOOK: OnceLock<Box<dyn Fn() + Send + Sync>> = OnceLock::new();

/// A request on its way through the thread; its answer keeps its place in the
/// queue and the buffers Linux gave.
#[derive(Debug)]
pub(super) struct Request {
    /// The device resets before this one; an answer from before the last is stale.
    pub(super) resets: u64,
    pub(super) queue: usize,
    pub(super) head: u16,
    pub(super) chain: Vec<Descriptor>,
    pub(super) bytes: Vec<u8>,
}

/// With its reply, `None` where Linux expects none.
pub(super) type Answered = (Request, Option<Vec<u8>>);

enum Job {
    Answer(Request, usize),
    Save(Sender<Vec<u8>>),
    Restore(Vec<u8>, u64),
}

/// Dropping it lets the thread end; one that waits for a file ends after that.
#[derive(Debug)]
pub(super) struct Worker {
    jobs: Sender<Job>,
    answers: Arc<Mutex<Vec<Answered>>>,
}

impl Worker {
    pub(super) fn start(folder: PathBuf) -> Self {
        let (jobs, queue) = channel();
        let answers = Arc::<Mutex<Vec<_>>>::default();
        let ready = Arc::clone(&answers);
        std::thread::Builder::new()
            .name("bv-shared-folder".into())
            .spawn(move || run(FolderServer::new(folder), &queue, &ready))
            .expect("spawn the shared folder's thread");
        Self { jobs, answers }
    }

    fn send(&self, job: Job) {
        let _ = self.jobs.send(job);
    }

    pub(super) fn ask(&self, request: Request, room: usize) {
        self.send(Job::Answer(request, room));
    }

    pub(super) fn take_answers(&self) -> Vec<Answered> {
        std::mem::take(&mut lock(&self.answers))
    }

    pub(super) fn save(&self, wait: Duration) -> io::Result<Vec<u8>> {
        let (reply, saved) = channel();
        self.send(Job::Save(reply));
        saved
            .recv_timeout(wait)
            .map_err(|_| io::Error::other("the shared folder does not answer"))
    }

    pub(super) fn restore(&self, state: Vec<u8>, resets: u64) {
        self.send(Job::Restore(state, resets));
    }
}

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

fn run(mut server: FolderServer, jobs: &Receiver<Job>, answers: &Mutex<Vec<Answered>>) {
    let mut resets = 0;
    while let Ok(job) = jobs.recv() {
        match job {
            Job::Answer(mut request, room) => {
                if std::mem::replace(&mut resets, request.resets) != request.resets {
                    server.reset();
                }
                let reply = server.answer(&request.bytes, room);
                request.bytes = Vec::new();
                lock(answers).push((request, reply));
                if let Some(hook) = ANSWER_READY_HOOK.get() {
                    hook();
                }
            }
            Job::Save(reply) => {
                let _ = reply.send(server.save());
            }
            Job::Restore(state, at) => {
                server.restore(&state);
                resets = at;
            }
        }
    }
}
