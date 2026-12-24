import Foundation

/// Rollback mode: each session runs on APFS copies of the Windows disk and UEFI variables in `metadata/rollback`
/// (the VMM's managed/runtime.rs), and the runner deletes them when Windows shuts down. The VM's own disk is only
/// read, so a crash or power loss can't leave it half changed. The copies last through a Windows restart and a
/// suspend.
enum HvfRollback {
    static func directory(bundlePath: String) -> URL {
        URL(fileURLWithPath: bundlePath).appendingPathComponent("metadata/rollback", isDirectory: true)
    }

    /// `BVROLLBACK failed: <reason>`: nothing ran, because Windows would have kept its changes.
    static func failedText(_ line: String) -> String {
        line.contains("can't clone files")
            ? "The drive that holds this VM isn’t APFS, so BridgeVM can’t discard changes there. Turn off Discard changes at shutdown in Settings, then start Windows again."
            : "BridgeVM couldn’t prepare the disk copy for discarding changes. Free up space on the drive that holds the VM, or turn off Discard changes at shutdown in Settings, then start Windows again."
    }

    static func discardCopies(bundlePath: String) {
        try? FileManager.default.removeItem(at: directory(bundlePath: bundlePath))
    }
}
