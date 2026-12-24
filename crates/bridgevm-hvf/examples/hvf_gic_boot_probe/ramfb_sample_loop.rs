//! Framebuffer samples a set time after boot (`BRIDGEVM_RAMFB_SAMPLE_MS`).

use std::time::{Duration, Instant};

pub(crate) struct RamfbSampleLoop {
    start: Instant,
    /// The samples still to take.
    delays: Vec<Duration>,
}

impl RamfbSampleLoop {
    pub(crate) fn from_env() -> Self {
        let value = std::env::var("BRIDGEVM_RAMFB_SAMPLE_MS");
        Self::parse(value.as_deref().unwrap_or("1000,5000,15000"))
    }

    pub(crate) fn parse(value: &str) -> Self {
        let delays: Result<Vec<u64>, _> = value.split(',').map(|ms| ms.trim().parse()).collect();
        let delays = delays.unwrap_or_else(|_| {
            println!("ramfb sample schedule rejected: {value:?} samples=0");
            Vec::new()
        });
        Self {
            start: Instant::now(),
            delays: delays.into_iter().map(Duration::from_millis).collect(),
        }
    }

    /// The labels of the samples now due, each once.
    pub(crate) fn take_due(&mut self, now: Instant) -> Vec<String> {
        let start = self.start;
        let mut labels = Vec::new();
        self.delays.retain(|delay| {
            let due = now >= start + *delay;
            if due {
                labels.push(format!("ramfb-sample-{}ms", delay.as_millis()));
            }
            !due
        });
        labels
    }

    /// Checked after every exit, without the platform lock.
    pub(crate) fn due(&self, now: Instant) -> bool {
        self.delays.iter().any(|delay| now >= self.start + *delay)
    }
}
