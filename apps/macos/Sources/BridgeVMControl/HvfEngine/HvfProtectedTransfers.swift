import Foundation

/// UI entry points only. A failed session does not prove the operation rolled
/// back; callers must not report restoration of the original location.
enum HvfProtectedTransfers {
    static func clone(name: String, template: VMConfig, libraryRoot: URL, storageDir: URL? = nil,
                      job: VMCloneJob = VMCloneJob(), keyStore: VTPMStateKeyManaging = KeychainVTPMStateKeyStore()) -> VMConfig? {
        HvfMediaLeaseSession.withCopyOwnership(config: template) { afterCopy in
            // The lease covers the media, not vm.json. A data disk added during the copy would
            // otherwise be missing from the duplicate’s settings. Stop before key custody.
            let current = { VMLibrary.isCurrentRegistration(template, rootURL: libraryRoot) }
            return VMLibrary.cloneWindowsHVF(name: name, template: template, storageDir: storageDir, libraryRoot: libraryRoot,
                keyStore: keyStore, job: job, beforeCopy: current, afterCopy: { afterCopy() && current() })
        }
    }

    static func move(_ config: VMConfig, to destination: URL, rootURL: URL) -> VMConfig? {
        try? HvfMediaLeaseSession.withOwnership(config: config) {
            VMLibrary.moveWindowsHVFBundle(config, to: destination, rootURL: rootURL)
        }
    }
}

extension HvfProtectedTransfers {
    static func delete(_ config: VMConfig, rootURL: URL) -> Bool {
        if let unavailable = HvfUnavailableMediaDeletion.delete(config, rootURL: rootURL) { return unavailable }
        return (try? HvfDeletionOwnership.withOwnership(config: config, rootURL: rootURL) {
            LibraryDeletionReferences.delete(config, rootURL: rootURL) }) == true
    }
}

/// The pending path is for never-started registrations, not interrupted installs.
/// App action admission serializes same-app owners; this is not a script or
/// cross-library installation lock.
enum HvfDeletionOwnership {
    static func withOwnership<T>(config: VMConfig, rootURL: URL,
                                 operation: () throws -> T) throws -> T {
        let pending = config.installPending == true
        return try HvfMediaLeaseSession.withOwnership(
            config: config, mode: pending ? .pendingDelete : .ordinary
        ) {
            // READY owns the absent logical media paths. Check the saved registration
            // and residue once, right before removal; the operation checks references.
            if pending { try HvfPendingDeletionGuard.validate(config, rootURL: rootURL) }
            return try operation()
        }
    }
}
