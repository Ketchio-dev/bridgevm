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

    /// As in the runner, remove only the known temporary files. Never follow a replacement folder link.
    @discardableResult
    static func discardCopies(bundlePath: String) -> Bool {
        let path = directory(bundlePath: bundlePath).path
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return errno == ENOENT }
        defer { close(fd) }
        for name in ["disk.raw", "vars.fd", "vars.fd.share-sync", "vars.fd.share-sync-puts", "vars.fd.share-sync-copies"] {
            if unlinkat(fd, name, 0) != 0, errno != ENOENT { return false }
        }
        _ = rmdir(path)
        return true
    }
}
