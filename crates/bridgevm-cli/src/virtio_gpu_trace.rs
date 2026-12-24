//! `bridgevm hvf virtio-gpu-trace-report`: summarizes a virtio-gpu JSONL trace
//! and lists what keeps it from passing the Windows 3D gate.

use crate::*;
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet};

/// VIRGL, RESOURCE_BLOB and CONTEXT_INIT.
const VENUS_FEATURES: u64 = 1 << 0 | 1 << 3 | 1 << 4;
const VERSION_1: u64 = 1 << 0;

#[derive(Default)]
struct Report {
    lines: usize,
    events: usize,
    invalid_lines: Vec<String>,
    /// What the trace showed at least once, under the name it is printed with.
    seen: BTreeSet<&'static str>,
    device_features: [Option<u64>; 2],
    driver_features: [Option<u64>; 2],
    durations: Vec<u64>,
    durations_by_name: BTreeMap<String, Vec<u64>>,
    submit_failures: BTreeMap<String, u64>,
    errors: Vec<String>,
    readbacks: u64,
    readback_bytes: u64,
    readback_ns: u64,
    readback_max_ns: u64,
    transfer_ns: u64,
    composite_ns: u64,
    deferred: u64,
    throttled: u64,
    blits: u64,
    blit_ns: u64,
    verify_matched: u64,
    verify_mismatched: u64,
}

pub(crate) fn run(args: &HvfVirtioGpuTraceReportArgs) -> Result<()> {
    let file = fs::File::open(&args.trace)
        .with_context(|| format!("failed to open virtio-gpu trace {}", args.trace.display()))?;
    let report = Report::read(BufReader::new(file))?;
    let blockers = report.blockers();
    print!("{}", report.text(args, &blockers));
    if args.require_p3_gate && !blockers.is_empty() {
        bail!("virtio-gpu P3 trace gate failed: {}", blockers.join("; "));
    }
    Ok(())
}

fn text<'a>(event: &'a Value, key: &str) -> &'a str {
    event[key].as_str().unwrap_or("UNKNOWN")
}

fn number(event: &Value, key: &str) -> u64 {
    event[key].as_u64().unwrap_or(0)
}

fn flag(event: &Value, key: &str) -> bool {
    event[key].as_bool().unwrap_or(false)
}

impl Report {
    fn read(trace: impl BufRead) -> Result<Self> {
        let mut report = Self::default();
        for (index, line) in trace.lines().enumerate() {
            let number = index + 1;
            let line = line.with_context(|| format!("failed to read trace line {number}"))?;
            if line.trim().is_empty() {
                continue;
            }
            report.lines += 1;
            match serde_json::from_str(&line) {
                Ok(event) => {
                    report.events += 1;
                    report.observe(&event, number);
                }
                Err(_) => report.invalid_lines.push(number.to_string()),
            }
        }
        Ok(report)
    }

    fn see(&mut self, fact: &'static str, seen: bool) {
        if seen {
            self.seen.insert(fact);
        }
    }

    fn observe(&mut self, event: &Value, line: usize) {
        match text(event, "event") {
            "device_init" => {
                self.see("Device initialized", true);
                self.see("3D backend attached", flag(event, "backend_3d"));
            }
            "backend_attached" => self.see("3D backend attached", true),
            "common_read" if text(event, "field") == "device_features" => {
                if let Some(word) = self
                    .device_features
                    .get_mut(number(event, "device_features_sel") as usize)
                {
                    *word = event["value"].as_u64();
                }
            }
            "driver_features" => {
                if let Some(word) = self
                    .driver_features
                    .get_mut(number(event, "select") as usize)
                {
                    *word = event["accepted"].as_u64();
                }
            }
            "queue_notify" => self.see(
                "Queue notify observed",
                event["valid"].as_bool().unwrap_or(true),
            ),
            "command" => self.observe_command(event, line),
            "fence_create" => {
                self.see("Fence create observed", true);
                self.see(
                    "Backend-parked fence observed",
                    flag(event, "backend_accepted") && text(event, "outcome") == "parked",
                );
            }
            "fence_complete" => self.see("Fence complete observed", true),
            "fence_deliver" => self.see("Fence deliver observed", true),
            "scanout_readback" => {
                let duration = number(event, "duration_ns");
                self.readbacks += 1;
                self.readback_bytes += number(event, "bytes");
                self.readback_ns += duration;
                self.readback_max_ns = self.readback_max_ns.max(duration);
                self.transfer_ns += number(event, "transfer_ns");
                self.composite_ns += number(event, "composite_ns");
                self.deferred += u64::from(number(event, "deferred") == 1);
            }
            "scanout_readback_throttled" => self.throttled += 1,
            "scanout_blit" => {
                self.blits += 1;
                self.blit_ns += number(event, "duration_ns");
            }
            "scanout_iosurface_verify" if flag(event, "matched") => self.verify_matched += 1,
            "scanout_iosurface_verify" => self.verify_mismatched += 1,
            _ => {}
        }
    }

    fn observe_command(&mut self, event: &Value, line: usize) {
        let name = text(event, "name");
        let response = text(event, "response_name");
        if let Some(duration) = event["duration_ns"].as_u64() {
            self.durations.push(duration);
            self.durations_by_name
                .entry(name.into())
                .or_default()
                .push(duration);
        }
        self.see("Fenced command observed", flag(event, "fenced"));
        match (name, response) {
            ("GET_CAPSET_INFO", "OK_CAPSET_INFO") => {
                let capset = number(event, "response_capset_id");
                self.see("GET_CAPSET_INFO OK", true);
                self.see(
                    "GET_CAPSET_INFO VIRGL/VIRGL2 id 1/2",
                    matches!(capset, 1 | 2),
                );
                self.see("GET_CAPSET_INFO VENUS id 4", capset == 4);
            }
            ("GET_CAPSET", "OK_CAPSET") => {
                let capset = number(event, "capset_id");
                self.see("GET_CAPSET OK", true);
                self.see("GET_CAPSET VIRGL/VIRGL2 id 1/2", matches!(capset, 1 | 2));
                self.see("GET_CAPSET VENUS id 4", capset == 4);
            }
            ("RESOURCE_CREATE_BLOB", "OK_NODATA") => self.see("RESOURCE_CREATE_BLOB OK", true),
            ("RESOURCE_CREATE_3D", "OK_NODATA") => self.see("RESOURCE_CREATE_3D OK", true),
            ("RESOURCE_ATTACH_BACKING", "OK_NODATA") => {
                self.see("RESOURCE_ATTACH_BACKING OK", true)
            }
            ("CTX_CREATE", "OK_NODATA") => {
                let capset = number(event, "context_init") & 0xff;
                self.see("CTX_CREATE OK", true);
                self.see(
                    "CTX_CREATE VIRGL/VIRGL2 context_init",
                    matches!(capset, 1 | 2),
                );
                self.see("CTX_CREATE VENUS context_init", capset == 4);
            }
            ("SUBMIT_3D", "OK_NODATA") => {
                self.see("SUBMIT_3D OK", true);
                self.see("SUBMIT_3D non-empty", number(event, "submit_size") > 0);
            }
            _ => {}
        }
        if response.starts_with("ERR_") {
            let label = |key: &str| match &event[key] {
                Value::Null => "unknown".to_string(),
                value => value.to_string(),
            };
            let sequence = event["seq"].as_u64().map_or("?".into(), |n| n.to_string());
            self.errors
                .push(format!("line {line}, seq {sequence}: {name} -> {response}"));
            if name == "SUBMIT_3D" {
                let command = if event["renderer_command_id"].is_null() {
                    "submit_first_command_id"
                } else {
                    "renderer_command_id"
                };
                let failure = format!(
                    "response={response} renderer_status={} command={} resource={} found={} backed={}",
                    label("renderer_status"),
                    label(command),
                    label("renderer_resource_id"),
                    label("renderer_resource_found"),
                    label("renderer_resource_backed"),
                );
                *self.submit_failures.entry(failure).or_default() += 1;
            }
        }
    }

    fn accepted(&self, word: usize, features: u64) -> bool {
        self.driver_features[word].is_some_and(|accepted| accepted & features == features)
    }

    /// The runtime's only 3D protocol is Venus, so every trace is held to it.
    fn blockers(&self) -> Vec<String> {
        let seen = |fact| self.seen.contains(fact);
        let fences = seen("Fenced command observed")
            && seen("Fence create observed")
            && (seen("Fence complete observed") || seen("Fence deliver observed"));
        let mut blockers = Vec::new();
        if !self.invalid_lines.is_empty() {
            blockers.push(format!(
                "invalid JSONL trace lines present: {}",
                self.invalid_lines.join(", ")
            ));
        }
        for (passed, blocker) in [
            (self.events > 0, "trace contains no parsed events"),
            (seen("Device initialized"), "missing device_init event"),
            (
                seen("3D backend attached"),
                "3D backend not attached in trace",
            ),
            (
                self.accepted(1, VERSION_1),
                "driver did not accept VIRTIO_F_VERSION_1",
            ),
            (
                seen("Queue notify observed"),
                "missing valid virtio-gpu queue_notify",
            ),
            (
                seen("GET_CAPSET_INFO OK"),
                "missing successful GET_CAPSET_INFO",
            ),
            (seen("GET_CAPSET OK"), "missing successful GET_CAPSET"),
            (seen("CTX_CREATE OK"), "missing successful CTX_CREATE"),
            (seen("SUBMIT_3D OK"), "missing successful SUBMIT_3D"),
            (
                seen("SUBMIT_3D non-empty"),
                "missing successful non-empty SUBMIT_3D",
            ),
            (
                seen("Backend-parked fence observed"),
                "missing backend-parked renderer fence",
            ),
            (
                fences,
                "missing fenced command plus fence create/completion/delivery",
            ),
        ]
        .into_iter()
        .chain(self.venus())
        {
            if !passed {
                blockers.push(blocker.into());
            }
        }
        blockers
    }

    fn venus(&self) -> [(bool, &'static str); 5] {
        let seen = |fact| self.seen.contains(fact);
        [
            (
                self.accepted(0, VENUS_FEATURES),
                "driver did not accept VIRGL, RESOURCE_BLOB, and CONTEXT_INIT",
            ),
            (
                seen("RESOURCE_CREATE_BLOB OK"),
                "missing successful RESOURCE_CREATE_BLOB",
            ),
            (
                seen("GET_CAPSET_INFO VENUS id 4"),
                "GET_CAPSET_INFO did not report VENUS capset id 4",
            ),
            (
                seen("GET_CAPSET VENUS id 4"),
                "missing successful GET_CAPSET for VENUS capset id 4",
            ),
            (
                seen("CTX_CREATE VENUS context_init"),
                "missing CTX_CREATE with VENUS context_init low byte 4",
            ),
        ]
    }

    fn text(&self, args: &HvfVirtioGpuTraceReportArgs, blockers: &[String]) -> String {
        let mut rows = vec![
            "BridgeVM HVF virtio-gpu trace report".to_string(),
            format!("Trace: {}", args.trace.display()),
        ];
        let mut row = |label: &str, value: String| rows.push(format!("{label}: {value}"));
        let seen = |fact: &str| self.seen.contains(fact).to_string();
        let word = |word: Option<u64>| word.map_or("missing".into(), |word| format!("{word:#x}"));
        let (requested, missing) = match args.protocol {
            VirtioGpuTraceProtocolChoice::Auto => ("auto", "unknown"),
            VirtioGpuTraceProtocolChoice::Venus => ("venus", "venus-missing"),
        };
        let venus = self.venus().iter().all(|(passed, _)| *passed);
        row("Requested protocol", requested.into());
        row(
            "Selected protocol",
            if venus { "venus" } else { missing }.into(),
        );
        row("Non-empty lines", self.lines.to_string());
        row("Parsed events", self.events.to_string());
        row("Invalid lines", self.invalid_lines.len().to_string());
        for fact in ["Device initialized", "3D backend attached"] {
            row(fact, seen(fact));
        }
        row("Device feature word0", word(self.device_features[0]));
        row("Device feature word1", word(self.device_features[1]));
        row("Driver feature word0", word(self.driver_features[0]));
        row("Driver feature word1", word(self.driver_features[1]));
        row(
            "VENUS feature set accepted",
            self.accepted(0, VENUS_FEATURES).to_string(),
        );
        row(
            "VIRTIO_F_VERSION_1 accepted",
            self.accepted(1, VERSION_1).to_string(),
        );
        for fact in [
            "Queue notify observed",
            "GET_CAPSET_INFO OK",
            "GET_CAPSET_INFO VIRGL/VIRGL2 id 1/2",
            "GET_CAPSET_INFO VENUS id 4",
            "GET_CAPSET OK",
            "GET_CAPSET VIRGL/VIRGL2 id 1/2",
            "GET_CAPSET VENUS id 4",
            "RESOURCE_CREATE_3D OK",
            "RESOURCE_ATTACH_BACKING OK",
            "RESOURCE_CREATE_BLOB OK",
            "CTX_CREATE OK",
            "CTX_CREATE VIRGL/VIRGL2 context_init",
            "CTX_CREATE VENUS context_init",
            "SUBMIT_3D OK",
            "SUBMIT_3D non-empty",
        ] {
            row(fact, seen(fact));
        }
        row(
            "Command duration p50/p95/p99 us",
            percentiles(&self.durations),
        );
        for name in ["SUBMIT_3D", "RESOURCE_FLUSH"] {
            let durations = self.durations_by_name.get(name);
            row(
                &format!("{name} duration p50/p95/p99 us"),
                percentiles(durations.map_or(&[], Vec::as_slice)),
            );
        }
        let failures = self
            .submit_failures
            .iter()
            .map(|(failure, count)| format!("count={count} {failure}"));
        row(
            "SUBMIT_3D failure groups",
            counted(failures.collect(), usize::MAX),
        );
        for fact in [
            "Fenced command observed",
            "Fence create observed",
            "Backend-parked fence observed",
            "Fence complete observed",
            "Fence deliver observed",
        ] {
            row(fact, seen(fact));
        }
        let average_us = |ns, count| format!("{:.3}", ratio(ns, count) / 1_000.0);
        row("Scanout readbacks", self.readbacks.to_string());
        row("Scanout throttled flushes", self.throttled.to_string());
        row("Scanout readback bytes", self.readback_bytes.to_string());
        row("Scanout readback duration ns", self.readback_ns.to_string());
        row(
            "Scanout readback average us",
            average_us(self.readback_ns, self.readbacks),
        );
        row(
            "Scanout readback max us",
            average_us(self.readback_max_ns, 1),
        );
        row(
            "Scanout readback transfer avg us",
            average_us(self.transfer_ns, self.readbacks),
        );
        row(
            "Scanout readback composite avg us",
            average_us(self.composite_ns, self.readbacks),
        );
        row(
            "Scanout readbacks deferred-serviced",
            self.deferred.to_string(),
        );
        row("Scanout IOSurface blits", self.blits.to_string());
        row(
            "Scanout IOSurface blit avg us",
            average_us(self.blit_ns, self.blits),
        );
        row(
            "Scanout IOSurface verify",
            format!(
                "{} matched / {} mismatched",
                self.verify_matched, self.verify_mismatched
            ),
        );
        row(
            "Scanout readback effective GB/s",
            format!("{:.3}", ratio(self.readback_bytes, self.readback_ns)),
        );
        let throttled = ratio(self.throttled, self.readbacks + self.throttled) * 100.0;
        row("Scanout throttle ratio", format!("{throttled:.2}%"));
        row("Error responses", counted(self.errors.clone(), 5));
        row(
            "P3 Windows 3D trace gate",
            if blockers.is_empty() { "PASS" } else { "FAIL" }.into(),
        );
        if blockers.is_empty() {
            row("Blockers", "none".into());
        } else {
            rows.push(format!("Blockers:\n- {}", blockers.join("\n- ")));
        }
        rows.join("\n") + "\n"
    }
}

fn ratio(value: u64, count: u64) -> f64 {
    if count == 0 {
        0.0
    } else {
        value as f64 / count as f64
    }
}

/// `none`, or how many there are and the first `shown` of them.
fn counted(items: Vec<String>, shown: usize) -> String {
    if items.is_empty() {
        return "none".into();
    }
    let list: Vec<_> = items.iter().take(shown).map(String::as_str).collect();
    format!("{}\n- {}", items.len(), list.join("\n- "))
}

fn percentiles(durations: &[u64]) -> String {
    let mut sorted = durations.to_vec();
    sorted.sort_unstable();
    [50, 95, 99]
        .map(|percent| {
            let rank = (sorted.len() * percent).div_ceil(100).max(1);
            let ns = sorted.get(rank - 1).copied().unwrap_or(0);
            format!("{:.3}", ns as f64 / 1_000.0)
        })
        .join(" / ")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scanout_readbacks_are_totalled() {
        let trace = r#"{"event":"scanout_readback","bytes":4096000,"duration_ns":800000}
{"event":"scanout_readback_throttled"}
{"event":"scanout_readback","bytes":4096000,"duration_ns":1200000}
"#;
        let args = HvfVirtioGpuTraceReportArgs {
            trace: "trace.jsonl".into(),
            protocol: VirtioGpuTraceProtocolChoice::Auto,
            require_p3_gate: false,
        };
        let text = Report::read(trace.as_bytes()).unwrap().text(&args, &[]);
        for row in [
            "Scanout readbacks: 2",
            "Scanout throttled flushes: 1",
            "Scanout readback average us: 1000.000",
            "Scanout readback max us: 1200.000",
            "Scanout readback effective GB/s: 4.096",
            "Scanout throttle ratio: 33.33%",
        ] {
            assert!(text.lines().any(|line| line == row), "{row}\n{text}");
        }
    }
}
