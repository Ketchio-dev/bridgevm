//! Typed AudioQueue callback-enqueue failure classification.

use std::ffi::c_void;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};

pub(super) unsafe fn dispose_failed_queue<T>(
    queue: *mut c_void,
    context: *mut T,
    dispose: unsafe extern "C" fn(*mut c_void, u8) -> i32,
) {
    let status = unsafe { dispose(queue, 1) };
    if status == 0 {
        unsafe { drop(Box::from_raw(context)) };
    } else {
        eprintln!("AudioQueueDispose cleanup failed with OSStatus {status} ({status:#010x})");
    }
}

const INVALID_RUN_STATE: i32 = -66_678;
const QUEUE_INVALIDATED: i32 = -66_671;
const ENQUEUE_DURING_RESET: i32 = -66_632;
const DISPOSAL_PENDING: i32 = -66_685;

/// Failure classes, in the order of `CallbackFailureCounters::counts`: the
/// line's reason and whether a stopping queue is expected to report it.
const CLASSES: [(&str, bool); 6] = [
    ("active-enqueue-failure", false),
    ("stopping-invalid-run-state", true),
    ("stopping-queue-invalidated", false),
    ("stopping-enqueue-during-reset", true),
    ("stopping-disposal-pending", true),
    ("stopping-unclassified", false),
];

#[derive(Default)]
pub(super) struct CallbackFailureCounters {
    stopping: AtomicBool,
    counts: [AtomicU64; CLASSES.len()],
}

impl CallbackFailureCounters {
    pub(super) fn begin_stopping(&self) {
        self.stopping.store(true, Ordering::Release);
    }

    pub(super) fn record(&self, status: i32) {
        let stopping = self.stopping.load(Ordering::Acquire);
        let class = match status {
            _ if !stopping => 0,
            INVALID_RUN_STATE => 1,
            QUEUE_INVALIDATED => 2,
            ENQUEUE_DURING_RESET => 3,
            DISPOSAL_PENDING => 4,
            _ => 5,
        };
        self.counts[class].fetch_add(1, Ordering::Relaxed);
        let (reason, expected) = CLASSES[class];
        let state = if stopping { "stopping" } else { "active" };
        eprintln!("hda CoreAudio callback enqueue: state={state} reason={reason} osstatus={status} expected={expected}");
    }

    /// The lifecycle records and the stats record, whose field set and order
    /// the report readers parse. `dropped` is drops, dropped_bytes,
    /// format_drops and ring_full_drops.
    pub(super) fn print_stats(&self, frames: u64, dropped: [u64; 4], [stop, dispose]: [i32; 2]) {
        for (operation, status) in [("stop", stop), ("dispose", dispose)] {
            println!(
                "hda CoreAudio lifecycle: operation={operation} osstatus={status} success={}",
                status == 0
            );
        }
        println!("{}", self.stats_record(frames, dropped, [stop, dispose]));
    }

    fn stats_record(&self, frames: u64, dropped: [u64; 4], [stop, dispose]: [i32; 2]) -> String {
        let counts = self.counts.each_ref().map(|n| n.load(Ordering::Relaxed));
        let [active, invalid_run_state, invalidated, during_reset, disposal, unclassified] = counts;
        let total: u64 = counts.iter().sum();
        let expected = invalid_run_state + during_reset + disposal;
        let [drops, dropped_bytes, format_drops, ring_full_drops] = dropped;
        format!(
            "hda CoreAudio stats: frames_rendered={frames} drops={drops} dropped_bytes={dropped_bytes} format_drops={format_drops} ring_full_drops={ring_full_drops} queue_stop_errors={} queue_dispose_errors={} callback_errors={total} callback_active_errors={active} callback_stopping_errors={} callback_expected_stopping_errors={expected} callback_unexpected_errors={} callback_stopping_invalid_run_state={invalid_run_state} callback_stopping_queue_invalidated={invalidated} callback_stopping_enqueue_during_reset={during_reset} callback_stopping_disposal_pending={disposal} callback_stopping_unclassified={unclassified}",
            u8::from(stop != 0),
            u8::from(dispose != 0),
            total - active,
            total - expected,
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_stopping_queues_own_refusals_are_expected() {
        let counters = CallbackFailureCounters::default();
        counters.record(INVALID_RUN_STATE);
        counters.begin_stopping();
        for status in [
            INVALID_RUN_STATE,
            QUEUE_INVALIDATED,
            ENQUEUE_DURING_RESET,
            DISPOSAL_PENDING,
            -50,
        ] {
            counters.record(status);
        }
        assert_eq!(
            counters.stats_record(9, [1, 2, 3, 4], [0, -1]),
            "hda CoreAudio stats: frames_rendered=9 drops=1 dropped_bytes=2 format_drops=3 \
             ring_full_drops=4 queue_stop_errors=0 queue_dispose_errors=1 callback_errors=6 \
             callback_active_errors=1 callback_stopping_errors=5 \
             callback_expected_stopping_errors=3 callback_unexpected_errors=3 \
             callback_stopping_invalid_run_state=1 callback_stopping_queue_invalidated=1 \
             callback_stopping_enqueue_during_reset=1 callback_stopping_disposal_pending=1 \
             callback_stopping_unclassified=1"
        );
    }
}
