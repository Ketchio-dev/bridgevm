//! Finding text in the guest's serial output as it grows.

pub(crate) fn contains_bytes(haystack: &[u8], needle: &[u8]) -> bool {
    haystack.windows(needle.len()).any(|w| w == needle)
}

#[derive(Default)]
pub(crate) struct SerialStopScans {
    shell_prompt: IncrementalSerialScan,
    shell_short_prompt: IncrementalSerialScan,
    linux_boot_cpu: IncrementalSerialScan,
    linux_version: IncrementalSerialScan,
    linux_panic: IncrementalSerialScan,
}

impl SerialStopScans {
    /// Stop a diagnostic boot probe on a recognizable milestone. In the app,
    /// a running VM can print another machine's entire boot log.
    pub(crate) fn probe_stop(
        &mut self,
        serial: &[u8],
        stop_on_linux: bool,
    ) -> Option<&'static str> {
        if !stop_on_linux {
            return None;
        }
        if self.linux_panic.contains_new(serial, b"Kernel panic") {
            return Some("serial reached Linux kernel panic");
        }
        if self
            .linux_boot_cpu
            .contains_new(serial, b"Booting Linux on physical CPU")
            || self.linux_version.contains_new(serial, b"Linux version")
        {
            return Some("serial reached Linux early boot");
        }
        if self
            .shell_prompt
            .contains_new(serial, b"UEFI Interactive Shell")
            || self.shell_short_prompt.contains_new(serial, b"Shell>")
        {
            return Some("serial reached UEFI shell");
        }
        None
    }
}

#[derive(Default)]
pub(crate) struct IncrementalSerialScan {
    pub(crate) scanned_len: usize,
    pub(crate) found: bool,
}

impl IncrementalSerialScan {
    pub(crate) fn contains_new(&mut self, haystack: &[u8], needle: &[u8]) -> bool {
        if self.found {
            return true;
        }
        if needle.is_empty() {
            self.found = true;
            return true;
        }
        let overlap = needle.len().saturating_sub(1);
        let start = self.scanned_len.saturating_sub(overlap).min(haystack.len());
        self.scanned_len = haystack.len();
        self.found = contains_bytes(&haystack[start..], needle);
        self.found
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_quoted_boot_log_does_not_end_an_app_session() {
        let mut scan = SerialStopScans::default();
        let log = b"Linux version 7.2\nTest log: Shell>\nNested guest: Kernel panic";
        for end in [17, 34, log.len()] {
            assert_eq!(scan.probe_stop(&log[..end], false), None);
        }
        assert_eq!(
            scan.probe_stop(log, true),
            Some("serial reached Linux kernel panic")
        );
        let mut shell = SerialStopScans::default();
        assert_eq!(
            shell.probe_stop(b"UEFI Interactive Shell", true),
            Some("serial reached UEFI shell")
        );
    }

    #[test]
    fn a_marker_split_between_two_scans_is_found() {
        let mut scan = IncrementalSerialScan::default();
        assert!(!scan.contains_new(b"BdsDxe: starting Boo", b"Boot0001"));
        assert!(scan.contains_new(b"BdsDxe: starting Boot0001", b"Boot0001"));
        assert!(scan.contains_new(b"", b"Boot0001"), "found once is found");
    }
}
