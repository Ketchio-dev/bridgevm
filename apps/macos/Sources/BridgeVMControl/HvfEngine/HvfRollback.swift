import Foundation

/// Rollback mode: each session runs on APFS copies of the Windows disk and UEFI variables in `metadata/rollback`
/// (the VMM's managed/runtime.rs), and the runner deletes them when Windows shuts down. The VM's own disk is only
/// read, so a crash or power loss can't leave it half changed. The copies last through a Windows restart and a
/// suspend.
enum HvfRollback {
    static let cleanupFailure = "BridgeVM couldn’t prepare a fresh temporary disk. Check that the VM’s drive is connected and its folder is writable, then start it again."
    static let shutdownWarning = "Shut Down discards changes to the system disk, including saved files. Copy files you need outside the VM first."

    static func directory(bundlePath: String) -> URL {
        URL(fileURLWithPath: bundlePath).appendingPathComponent("metadata/rollback", isDirectory: true)
    }

    /// `BVROLLBACK failed: <reason>`: nothing ran, because Windows would have kept its changes.
    static func failedText(_ line: String) -> String {
        line.contains("can't clone files")
            ? "BridgeVM couldn’t make a temporary copy of the system disk or boot settings. Check that the VM is on an APFS drive with free space, or turn off Discard changes at shutdown in Settings."
            : "BridgeVM couldn’t prepare the disk copy for discarding changes. Free up space on the drive that holds the VM, or turn off Discard changes at shutdown in Settings, then start Windows again."
    }

    static func discardCopies(bundlePath: String) {
        try? FileManager.default.removeItem(at: directory(bundlePath: bundlePath))
    }
}
