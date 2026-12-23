//! A fence the renderer retires after the kick's exit reaches the guest
//! through FENCE_DONE_HOOK and a queue-thread pass, with no vCPU exit.

use super::*;
use std::sync::mpsc::{self, Receiver, Sender};
use std::time::Duration;

const MESSAGE: MsixMessage = MsixMessage {
    vector: 1,
    address: 0x0808_0000,
    data: 0x41,
};

/// A device whose fenced response is parked until the renderer retires it.
struct FencePort {
    retired: Arc<AtomicBool>,
    delivered: bool,
    passes: Sender<()>,
    sent: Sender<MsixMessage>,
}

impl QueuePort for FencePort {
    fn service(&mut self, out: &mut Vec<MsixMessage>) -> bool {
        if self.retired.load(SeqCst) && !self.delivered {
            self.delivered = true;
            out.push(MESSAGE);
        }
        let _ = self.passes.send(());
        false
    }

    fn copy(&mut self, _: &mut Vec<MsixMessage>) -> bool {
        unreachable!("no pass queued a copy")
    }

    fn scanout(&mut self) -> Option<Instant> {
        None
    }

    fn send(&mut self, message: MsixMessage) -> HvReturn {
        let _ = self.sent.send(message);
        0
    }
}

fn started() -> (
    GpuQueueThread,
    Arc<AtomicBool>,
    Receiver<()>,
    Receiver<MsixMessage>,
) {
    let retired = Arc::new(AtomicBool::new(false));
    let ((passes, passed), (sent, received)) = (mpsc::channel(), mpsc::channel());
    let port_retired = Arc::clone(&retired);
    let queue = GpuQueueThread::spawn(Arc::default(), move || FencePort {
        retired: port_retired,
        delivered: false,
        passes,
        sent,
    });
    (queue, retired, passed, received)
}

#[test]
fn a_paced_frame_gets_another_pass_without_a_vcpu_exit_or_new_kick() {
    struct Paced(Sender<&'static str>, bool);
    impl QueuePort for Paced {
        fn service(&mut self, out: &mut Vec<MsixMessage>) -> bool {
            out.push(MESSAGE);
            false
        }
        fn scanout(&mut self) -> Option<Instant> {
            let _ = self.0.send("display");
            std::mem::take(&mut self.1).then(|| Instant::now() + Duration::from_millis(5))
        }
        fn copy(&mut self, _: &mut Vec<MsixMessage>) -> bool {
            unreachable!()
        }
        fn send(&mut self, _: MsixMessage) -> HvReturn {
            let _ = self.0.send("interrupt");
            0
        }
    }
    let (sent, received) = mpsc::channel();
    let queue = GpuQueueThread::spawn(Arc::default(), move || Paced(sent, true));
    for step in ["interrupt", "display", "display"] {
        assert_eq!(received.recv_timeout(Duration::from_secs(5)), Ok(step));
    }
    drop(queue);
    assert!(received.try_recv().is_err());
}

#[test]
fn a_fence_retired_after_the_exit_reaches_the_guest_without_a_vcpu_exit() {
    let (queue, retired, passed, received) = started();
    // The kick's pass parked the fenced response.
    passed.recv_timeout(Duration::from_secs(5)).unwrap();
    // No vCPU0 exists: the hook must not need one.
    let hook = queue.fence_done_hook(HvVcpuT::MAX);
    retired.store(true, SeqCst);
    hook();
    assert_eq!(
        received.recv_timeout(Duration::from_secs(5)),
        Ok(MESSAGE),
        "the retired fence's MSI never reached the guest"
    );
    // Stops and joins.
    drop(queue);
    assert!(received.try_recv().is_err(), "one fence, one MSI");
}
