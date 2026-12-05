import XCTest
@testable import BridgeVMControl

/// A VM whose Keychain key is gone (a new Mac, a Keychain reset) cannot start, and its error says to reset
/// the TPM identity: that reset archives the unreadable state and starts a new TPM instead of refusing.
final class VTPMResetMissingKeyTests: XCTestCase {
    func testResetStartsANewTPMWhenTheKeyForExistingStateIsMissing() throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let state = temp.appendingPathComponent("vtpm", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try Data("old-state".utf8).write(to: state.appendingPathComponent("tpm2-00.permall"))
        let store = VTPMDeletionTestKeyStore()
        XCTAssertThrowsError(try store.stateKey(for: "win11", allowCreation: false)) {
            XCTAssertEqual($0 as? VTPMStateSecurityError, .missingKeyForExistingState)
        }

        let result = try VTPMIdentityLifecycle(keyStore: store).resetIdentity(
            stableVMID: "win11", stateDirectory: state,
            now: Date(timeIntervalSince1970: 1_700_000_000),
            nonce: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!)

        let archive = try XCTUnwrap(result.archivedStatePath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: archive + "/tpm2-00.permall"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: state.path), [])
        XCTAssertFalse(try VTPMStateSecurity.stateDirectoryContainsData(at: state.path, fileManager: .default),
                       "the next start creates a new key")
        let receipt = try String(contentsOfFile: result.receiptPath, encoding: .utf8)
        XCTAssertTrue(receipt.contains("device-local key was missing"), receipt)
        XCTAssertFalse(receipt.contains("archivedKeyID\" : \""), receipt)
    }

    /// Any other Keychain failure (locked, denied) still stops the reset before anything moves.
    func testAKeychainReadFailureStillRefusesTheReset() throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let state = temp.appendingPathComponent("vtpm", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try Data("old-state".utf8).write(to: state.appendingPathComponent("tpm2-00.permall"))
        let store = VTPMDeletionTestKeyStore()
        store.keys["win11"] = Data(repeating: 1, count: KeychainVTPMStateKeyStore.keyLength)
        store.readError = VTPMStateSecurityError.keychainRead(-25308)
        XCTAssertThrowsError(try VTPMIdentityLifecycle(keyStore: store).resetIdentity(stableVMID: "win11", stateDirectory: state))
        XCTAssertTrue(FileManager.default.fileExists(atPath: state.appendingPathComponent("tpm2-00.permall").path))
        XCTAssertNotNil(store.keys["win11"])
    }
}
