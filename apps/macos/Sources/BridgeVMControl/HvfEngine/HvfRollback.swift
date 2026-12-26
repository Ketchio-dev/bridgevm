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
        line.contains("can't clone files") ? cloneFailure : copyFailure
    }

    static let cloneFailure = "The VM couldn’t start because BridgeVM couldn’t copy the system disk or boot settings. "
        + "Check that the VM is on an APFS drive with free space, or turn off Discard changes at shutdown in Settings."
    static let copyFailure = "The VM couldn’t start because BridgeVM couldn’t prepare the temporary disk copy. "
        + "Check write access to the VM’s folder and free space on its drive."

    static func discardCopies(bundlePath: String) {
        try? FileManager.default.removeItem(at: directory(bundlePath: bundlePath))
    }
}
