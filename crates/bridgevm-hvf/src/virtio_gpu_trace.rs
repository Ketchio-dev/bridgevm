use std::{
    fmt,
    fs::{File, OpenOptions},
    io::{BufWriter, Write},
    path::Path,
    time::{Duration, Instant},
};

/// A file trace keeps records in memory, off the vCPU's write path, until
/// this much is buffered, a record or a vCPU exit finds the oldest one this
/// old (`flush_if_stale`), the final report flushes it, or the recorder drops.
/// Every reader of the file reads it after the VMM has exited.
const BUFFER_BYTES: usize = 64 * 1024;
const FLUSH_AFTER: Duration = Duration::from_millis(250);

pub(crate) struct VirtioGpuTraceRecorder {
    sink: Option<TraceSink>,
    seq: u64,
    line_scratch: String,
    /// When the oldest record not yet flushed to the file was written.
    unflushed_since: Option<Instant>,
}

enum TraceSink {
    Stdout,
    File(BufWriter<File>),
}

impl fmt::Debug for VirtioGpuTraceRecorder {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("VirtioGpuTraceRecorder")
            .field("enabled", &self.sink.is_some())
            .field("seq", &self.seq)
            .finish()
    }
}

impl Default for VirtioGpuTraceRecorder {
    fn default() -> Self {
        Self::from_env()
    }
}

impl VirtioGpuTraceRecorder {
    pub(crate) fn from_env() -> Self {
        if let Ok(path) = std::env::var("BRIDGEVM_VIRTIO_GPU_TRACE_JSONL") {
            if !path.trim().is_empty() {
                return Self::file(path);
            }
        }

        match std::env::var("BRIDGEVM_VIRTIO_GPU_TRACE") {
            Ok(value) if trace_truthy(&value) => Self {
                sink: Some(TraceSink::Stdout),
                seq: 0,
                line_scratch: String::new(),
                unflushed_since: None,
            },
            Ok(value) if !value.trim().is_empty() && !trace_falsey(&value) => Self::file(value),
            _ => Self::disabled(),
        }
    }

    pub(crate) fn disabled() -> Self {
        Self {
            sink: None,
            seq: 0,
            line_scratch: String::new(),
            unflushed_since: None,
        }
    }

    fn file(path: impl AsRef<Path>) -> Self {
        match OpenOptions::new()
            .create(true)
            .append(true)
            .open(path.as_ref())
        {
            Ok(file) => Self {
                sink: Some(TraceSink::File(BufWriter::with_capacity(
                    BUFFER_BYTES,
                    file,
                ))),
                seq: 0,
                line_scratch: String::new(),
                unflushed_since: None,
            },
            Err(error) => {
                eprintln!(
                    "virtio-gpu trace: disabling recorder; failed to open {}: {error}",
                    path.as_ref().display()
                );
                Self::disabled()
            }
        }
    }

    #[cfg(test)]
    pub(crate) fn test_file(path: impl AsRef<Path>) -> Self {
        Self::file(path)
    }

    pub(crate) fn enabled(&self) -> bool {
        self.sink.is_some()
    }

    pub(crate) fn record(&mut self, event: &str, fields: impl AsRef<str>) {
        if self.sink.is_none() {
            return;
        }
        self.seq = self.seq.saturating_add(1);
        self.line_scratch.clear();
        let _ = fmt::write(
            &mut self.line_scratch,
            format_args!("{{\"seq\":{},\"event\":", self.seq),
        );
        write_json_string(&mut self.line_scratch, event);
        self.line_scratch.push_str(fields.as_ref());
        self.line_scratch.push_str(" }\n");
        match self.sink.as_mut().unwrap() {
            TraceSink::Stdout => {
                print!("{}", self.line_scratch);
                return;
            }
            TraceSink::File(file) => {
                let _ = file.write_all(self.line_scratch.as_bytes());
            }
        }
        match self.unflushed_since {
            None => self.unflushed_since = Some(Instant::now()),
            Some(_) => self.flush_if_stale(),
        }
    }

    /// Flush when the oldest buffered record is `FLUSH_AFTER` old; cheap
    /// enough for every vCPU exit.
    pub(crate) fn flush_if_stale(&mut self) {
        if self
            .unflushed_since
            .is_some_and(|since| since.elapsed() >= FLUSH_AFTER)
        {
            self.flush();
        }
    }

    pub(crate) fn flush(&mut self) {
        if let Some(TraceSink::File(file)) = self.sink.as_mut() {
            let _ = file.flush();
        }
        self.unflushed_since = None;
    }
}

#[cfg(test)]
fn json_string(value: &str) -> String {
    let mut out = String::with_capacity(value.len() + 2);
    write_json_string(&mut out, value);
    out
}

pub(crate) fn write_json_string(out: &mut String, value: &str) {
    out.push('"');
    for ch in value.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            '\u{08}' => out.push_str("\\b"),
            '\u{0c}' => out.push_str("\\f"),
            ch if ch.is_control() => {
                let _ = fmt::write(out, format_args!("\\u{:04x}", ch as u32));
            }
            ch => out.push(ch),
        }
    }
    out.push('"');
}

/// Env gate for the venus KMD start-path stdout trace. The Windows venus
/// WDDM miniport crashes during DxgkDdiStartDevice with no bugcheck, so the
/// only forensic record is the host-side log of every device access the KMD
/// made and what we returned; `BRIDGEVM_TRACE_VENUS_START=1` prints those as
/// `venus-start:` lines on stdout (run.log) alongside the JSONL recorder.
pub(crate) fn venus_start_trace_enabled() -> bool {
    static ENABLED: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ENABLED.get_or_init(|| {
        std::env::var("BRIDGEVM_TRACE_VENUS_START")
            .ok()
            .is_some_and(|value| matches!(value.trim(), "1" | "true" | "yes" | "on"))
    })
}

fn trace_truthy(value: &str) -> bool {
    matches!(
        value.trim(),
        "1" | "true" | "TRUE" | "yes" | "YES" | "stdout" | "STDOUT"
    )
}

fn trace_falsey(value: &str) -> bool {
    matches!(value.trim(), "0" | "false" | "FALSE" | "no" | "NO")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn json_string_escapes_control_characters() {
        assert_eq!(
            json_string("gpu \"trace\"\\line\n"),
            "\"gpu \\\"trace\\\"\\\\line\\n\""
        );
    }

    #[test]
    fn file_recorder_writes_jsonl_events() {
        let path = std::env::temp_dir().join(format!(
            "bridgevm-virtio-gpu-trace-{}-{}.jsonl",
            std::process::id(),
            unique_suffix()
        ));
        let mut recorder = VirtioGpuTraceRecorder::test_file(&path);
        recorder.record("command", ",\"typ\":256,\"name\":\"GET_DISPLAY_INFO\"");
        drop(recorder);

        let contents = std::fs::read_to_string(&path).unwrap();
        let _ = std::fs::remove_file(path);
        assert!(contents.contains("\"seq\":1"));
        assert!(contents.contains("\"event\":\"command\""));
        assert!(contents.contains("\"typ\":256"));
        assert!(contents.ends_with('\n'));
    }

    #[test]
    fn file_recorder_reuses_line_scratch_across_records() {
        let path = std::env::temp_dir().join(format!(
            "bridgevm-virtio-gpu-trace-reuse-{}-{}.jsonl",
            std::process::id(),
            unique_suffix()
        ));
        let mut recorder = VirtioGpuTraceRecorder::test_file(&path);
        recorder.record("first", ",\"payload\":\"abcdefghijklmnopqrstuvwxyz\"");
        let cap = recorder.line_scratch.capacity();
        let ptr = recorder.line_scratch.as_ptr();

        recorder.record("second", ",\"payload\":\"x\"");

        assert_eq!(recorder.line_scratch.capacity(), cap);
        assert_eq!(recorder.line_scratch.as_ptr(), ptr);
        drop(recorder);
        let contents = std::fs::read_to_string(&path).unwrap();
        let _ = std::fs::remove_file(path);
        assert_eq!(contents.lines().count(), 2);
        assert!(contents.contains("\"event\":\"second\""));
    }

    #[test]
    fn file_records_are_buffered_and_all_arrive_in_order_after_drop() {
        let path = std::env::temp_dir().join(format!(
            "bridgevm-virtio-gpu-trace-buffered-{}-{}.jsonl",
            std::process::id(),
            unique_suffix()
        ));
        let mut recorder = VirtioGpuTraceRecorder::test_file(&path);
        recorder.record("command", ",\"n\":1");
        let read = || std::fs::read_to_string(&path).unwrap();
        assert_eq!(
            read(),
            "",
            "a record waits in memory, not on the vCPU's write"
        );
        // More than the buffer holds: the overflow reaches the file meanwhile.
        let records = 3 * BUFFER_BYTES / 40;
        for n in 2..=records {
            recorder.record("command", format!(",\"n\":{n}"));
        }
        assert!(!read().is_empty());
        drop(recorder);

        let contents = read();
        let _ = std::fs::remove_file(&path);
        let lines: Vec<&str> = contents.lines().collect();
        assert_eq!(lines.len(), records);
        for (index, line) in lines.iter().enumerate() {
            let seq = index + 1;
            assert!(line.starts_with(&format!("{{\"seq\":{seq},")), "{line}");
            assert!(line.contains(&format!("\"n\":{seq} ")), "{line}");
        }
    }

    #[test]
    fn a_stale_record_reaches_the_file_without_another_record() {
        let path = std::env::temp_dir().join(format!(
            "bridgevm-virtio-gpu-trace-stale-{}-{}.jsonl",
            std::process::id(),
            unique_suffix()
        ));
        let mut recorder = VirtioGpuTraceRecorder::test_file(&path);
        recorder.record("command", "");
        recorder.flush_if_stale();
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "", "still fresh");
        recorder.unflushed_since = Instant::now().checked_sub(FLUSH_AFTER);
        recorder.flush_if_stale();
        let contents = std::fs::read_to_string(&path).unwrap();
        let _ = std::fs::remove_file(&path);
        assert_eq!(contents.lines().count(), 1);
        assert!(recorder.unflushed_since.is_none());
    }

    fn unique_suffix() -> u128 {
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    }
}
