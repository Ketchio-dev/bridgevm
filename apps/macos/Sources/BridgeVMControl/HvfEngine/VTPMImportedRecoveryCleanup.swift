import Foundation

enum VTPMImportedRecoveryCleanupError: LocalizedError {
    case keyMismatch
    var errorDescription: String? { "The current vTPM key does not match the selected recovery package." }
}

extension VTPMIdentityLifecycle {
    func removeImportedRecovery(destinationStableVMID: String, stateDirectory: URL,
        packageURL: URL, recoveryCode: String) throws {
        // Deleting a key stays strict: only for the very state the package was made from.
        var expected = try importedRecoveryKey(stateDirectory: stateDirectory,
            packageURL: packageURL, recoveryCode: recoveryCode, acceptingNewerState: false)
        defer { expected.resetBytes(in: expected.indices) }
        var existing = try keyStore.stateKey(for: destinationStableVMID, allowCreation: false)
        defer { existing.resetBytes(in: existing.indices) }
        guard expected.count == existing.count else { throw VTPMImportedRecoveryCleanupError.keyMismatch }
        var difference: UInt8 = 0
        for index in expected.indices { difference |= expected[index] ^ existing[index] }
        guard difference == 0 else { throw VTPMImportedRecoveryCleanupError.keyMismatch }
        try keyStore.deleteStateKey(for: destinationStableVMID)
    }
}
