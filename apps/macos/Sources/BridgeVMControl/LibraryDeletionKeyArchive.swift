import Foundation

struct LibraryDeletionResult: Equatable {
    let outcome: LibraryDeletionOutcome
    var warning: String? = nil
}

typealias LibraryDeletionOperation = @Sendable (VMConfig, URL, () -> Bool) -> LibraryDeletionResult

/// Library deletion, then retirement of the removed VM's vTPM key (keyed by its
/// slug). Only an HVF entry whose managed bundle was removed retires the key; a
/// registration-only removal leaves a bundle whose vTPM state still needs it.
/// A failed retirement is a warning: it never fails or reverts the deletion.
enum LibraryDeletionKeyArchive {
    static let live: LibraryDeletionOperation = {
        LibraryDeletionKeyArchive.perform($0, rootURL: $1, isRunning: $2, keyStore: KeychainVTPMStateKeyStore())
    }

    static func perform(_ config: VMConfig, rootURL: URL, isRunning: () -> Bool, keyStore: VTPMStateKeyManaging,
                        delete: (VMConfig, URL) -> Bool = LibraryDeletionProtection.delete) -> LibraryDeletionResult {
        // Decided immediately before removal: afterwards the entry is gone.
        var impact = VMLibraryDeletionImpact.registrationOnly
        let outcome = LibraryDeletionAction.perform(isRunning: isRunning) {
            impact = VMLibrary.deletionImpact(for: config, rootURL: rootURL)
            return delete(config, rootURL)
        }
        guard outcome == .deleted, config.engineKind == .hvfEngine, impact == .managedBundleDeleted else {
            return LibraryDeletionResult(outcome: outcome)
        }
        let archive = VTPMIdentityLifecycle(keyStore: keyStore).archiveDeletedIdentity(stableVMID: config.slug)
        guard case let .failed(reason) = archive else { return LibraryDeletionResult(outcome: .deleted) }
        NSLog("Could not archive the deleted VM’s vTPM key: %@", reason)
        // The key stays under the VM's ID, which BridgeVM makes from the name.
        return LibraryDeletionResult(outcome: .deleted, warning: "BridgeVM deleted \(config.name), but couldn’t remove "
            + "its TPM key from your keychain. Give your next VM a different name so it doesn’t reuse that key.")
    }
}

enum LibraryDeletionOutcome: Equatable {
    case deleted
    case running
    case failed
}

enum LibraryDeletionAction {
    static func perform(isRunning: () -> Bool, delete: () -> Bool) -> LibraryDeletionOutcome {
        guard !isRunning() else { return .running }
        return delete() ? .deleted : .failed
    }
}

enum LibraryDeletionProtection: Equatable {
    case nativeMediaLease
    case registration

    static func mode(for config: VMConfig) -> Self {
        config.engineKind == .hvfEngine ? .nativeMediaLease : .registration
    }

    static func delete(_ config: VMConfig, rootURL: URL) -> Bool {
        switch mode(for: config) {
        case .nativeMediaLease: return HvfProtectedTransfers.delete(config, rootURL: rootURL)
        case .registration: return LibraryDeletionReferences.delete(config, rootURL: rootURL)
        }
    }
}
