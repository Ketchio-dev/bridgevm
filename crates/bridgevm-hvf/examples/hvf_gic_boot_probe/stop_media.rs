//! Stop-time media persistence and its records in the final host report.
//!
//! Each write prints its `NVMe disk written back: PATH (N bytes)` line when it
//! completes, before the final report and in the same run.log as guest agent
//! output. The same outcomes come back as `host media: ` records, which
//! final_report.rs prints on the lines right after the report's stop record,
//! inside host framing; scripts/live-gates/hvf_host_media.py and
//! scripts/hvf-terminal-report.sh read them only there. A failed write panics
//! before the report, so no framed report exists and every reader fails closed;
//! every configured namespace is attempted before any persistence failure panics.

use crate::guest_text::escape_guest_text;
use crate::*;
use bridgevm_hvf::snapshot_pair::managed::runtime::RuntimeLease;
use std::os::unix::ffi::OsStrExt;

/// Saves the UEFI vars and flushes each written-back disk, printing each
/// completed one now, and returns the framed records in that order.
///
/// A failed vars write (a full Mac disk at stop) still panics, but only after
/// the disks are flushed: the guest's data matters more than its firmware
/// settings, and the vars file itself is replaced atomically.
pub(crate) fn persist_stop_media(
    platform: &mut VirtPlatform,
    media: &VirtBootMediaConfig,
    owner: &mut RuntimeLease,
) -> Vec<String> {
    let (mut records, mut errors) = (Vec::new(), Vec::new());
    let mut saved = |subject, path: &Path, bytes, result: std::io::Result<()>| match result {
        Ok(()) => {
            println!("{subject} written back: {} ({bytes} bytes)", path.display());
            records.push(record(subject, path, bytes));
        }
        Err(error) => errors.push(format!("save {subject} {}: {error}", path.display())),
    };
    if media.flash_vars.write_back {
        let vars = platform.flash_vars_image();
        let result = owner.persist_vars(vars);
        saved("UEFI vars", &media.flash_vars.path, vars.len() as u64, result);
    }
    if let Some(disk) = media.nvme_disk.as_ref().filter(|disk| disk.write_back) {
        let result = platform.flush_nvme_disk();
        saved("NVMe disk", &disk.path, platform.nvme_disk_len(), result);
    }
    if let Some(target) = media.nvme_target.as_ref().filter(|disk| disk.write_back) {
        let result = platform.flush_nvme_second_namespace_disk();
        let bytes = platform.nvme_second_namespace_disk_len().unwrap_or(0);
        saved("NVMe target namespace (NSID 2)", &target.path, bytes, result);
    }
    if let Err(error) = platform.flush_nvme_data_disks() {
        errors.push(format!("flush data disks: {error}"));
    }
    bridgevm_hvf::host_log::assert_final_save(&errors);
    records
}

/// One framed record. The host path is escaped like guest text, so every
/// record stays one ASCII line.
fn record(subject: &str, path: &Path, bytes: u64) -> String {
    let path = escape_guest_text(path.as_os_str().as_bytes());
    format!("host media: {subject} written back: {path} ({bytes} bytes)")
}

#[cfg(test)]
#[path = "stop_media_tests.rs"]
mod tests;
