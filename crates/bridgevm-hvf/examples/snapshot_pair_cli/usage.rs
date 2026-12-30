use std::process::ExitCode;
pub(super) fn usage() -> ExitCode {
    eprintln!(
        "usage:\n  \
         snapshot_pair_cli import-disk <disk> <dest>\n  \
         snapshot_pair_cli export-data <absolute-data-disk> <new-directory>\n  \
         snapshot_pair_cli create <disk> <vars> <dest> <vm-id>\n  \
         snapshot_pair_cli export <disk> <vars> <dest> <vm-id>\n  \
         snapshot_pair_cli export-saved <snapshot-dir> <dest> <vm-id>\n  \
         snapshot_pair_cli verify <snapshot-dir>\n  \
         snapshot_pair_cli verify-memory <saved-state>\n  \
         snapshot_pair_cli restore <snapshot-dir> <disk> <vars>\n  \
         snapshot_pair_cli restore-saving <selected-snapshot> <disk> <vars> <fresh-empty-snapshot-folder> <vm-id>\n  \
         snapshot_pair_cli lease <disk> <vars>\n  \
         snapshot_pair_cli lease-pending-delete <disk> <vars>\n  \
         snapshot_pair_cli digest <disk> <vars>\n  \
         snapshot_pair_cli size <disk> <vars>\n  \
         snapshot_pair_cli grow <disk> <vars> <bytes> [expected-bytes]\n  \
         snapshot_pair_cli convert-to-raw <qcow2-vhd-vhdx-or-hdd> <raw>"
    );
    ExitCode::from(2)
}
