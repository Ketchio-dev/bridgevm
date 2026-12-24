//! Finding text in the guest's serial output as it grows.

pub(crate) fn contains_bytes(haystack: &[u8], needle: &[u8]) -> bool {
    haystack.windows(needle.len()).any(|w| w == needle)
}

#[derive(Default)]
pub(crate) struct SerialStopScans {
    pub(crate) shell_prompt: IncrementalSerialScan,
    pub(crate) shell_short_prompt: IncrementalSerialScan,
    pub(crate) linux_boot_cpu: IncrementalSerialScan,
    pub(crate) linux_version: IncrementalSerialScan,
    pub(crate) linux_panic: IncrementalSerialScan,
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
    fn a_marker_split_between_two_scans_is_found() {
        let mut scan = IncrementalSerialScan::default();
        assert!(!scan.contains_new(b"BdsDxe: starting Boo", b"Boot0001"));
        assert!(scan.contains_new(b"BdsDxe: starting Boot0001", b"Boot0001"));
        assert!(scan.contains_new(b"", b"Boot0001"), "found once is found");
    }
}
