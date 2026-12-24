//! The `hda poll:` record: whether playback was polled in time.
//!
//! Guest PCM advances only when something polls the controller, and one poll
//! plays at most MAX_POLL_ELAPSED of host time. The record counts running polls by
//! the gap since the previous one (the first after RUN only takes the time base),
//! the longest gap, the polls the cap shortened and the host time it dropped, BDL
//! entries completed with IOC, the most that one poll completed, and MSIs sent
//! while playback ran. It covers the whole process, across controller resets, and
//! prints as the controller is dropped if anything played.

use super::*;

/// Upper bounds of the gap buckets; a longer gap is one the cap shortens.
const GAP_BOUNDS: [Duration; 4] = [
    Duration::from_millis(10),
    Duration::from_millis(20),
    Duration::from_millis(50),
    MAX_POLL_ELAPSED,
];

#[derive(Default)]
pub(crate) struct PollCounts {
    gaps: [u64; 5],
    max_gap: Duration,
    capped: u64,
    capped_lost: Duration,
    iocs: u64,
    iocs_this_poll: u64,
    max_iocs_per_poll: u64,
    msis: u64,
}

impl PollCounts {
    /// A running poll begins, `gap` after the previous one of this run.
    pub(crate) fn note_poll(&mut self, gap: Option<Duration>) {
        self.iocs_this_poll = 0;
        let Some(gap) = gap else {
            return;
        };
        let bucket = GAP_BOUNDS.iter().position(|&bound| gap <= bound);
        self.gaps[bucket.unwrap_or(GAP_BOUNDS.len())] += 1;
        self.max_gap = self.max_gap.max(gap);
        if gap > MAX_POLL_ELAPSED {
            self.capped += 1;
            self.capped_lost += gap - MAX_POLL_ELAPSED;
        }
    }

    pub(crate) fn note_ioc(&mut self) {
        self.iocs += 1;
        self.iocs_this_poll += 1;
        self.max_iocs_per_poll = self.max_iocs_per_poll.max(self.iocs_this_poll);
    }

    pub(crate) fn note_msi(&mut self) {
        self.msis += 1;
    }

    pub(crate) fn record(&self) -> String {
        let [le10, le20, le50, le100, over] = self.gaps;
        format!(
            "hda poll: polls={} gap_le_10ms={le10} gap_le_20ms={le20} gap_le_50ms={le50} gap_le_100ms={le100} gap_gt_100ms={over} max_gap_ms={} capped_polls={} capped_lost_ms={} ioc_completions={} max_iocs_per_poll={} msis_sent={}",
            self.gaps.iter().sum::<u64>(),
            self.max_gap.as_millis(),
            self.capped,
            self.capped_lost.as_millis(),
            self.iocs,
            self.max_iocs_per_poll,
            self.msis
        )
    }
}

impl Drop for PollCounts {
    fn drop(&mut self) {
        if self.gaps != [0; 5] {
            println!("{}", self.record());
        }
    }
}
