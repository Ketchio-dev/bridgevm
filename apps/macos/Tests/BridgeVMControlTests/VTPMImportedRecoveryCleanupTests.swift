import CryptoKit
import XCTest
@testable import BridgeVMControl

private final class CleanupRecoveryStore: VTPMStateKeyManaging {
    var keys: [String: Data] = [:]
    func stateKey(for stableVMID: String, allowCreation: Bool) throws -> Data {
        guard let key = keys[stableVMID] else { throw VTPMStateSecurityError.missingKeyForExistingState }
        return key
    }
    func replaceStateKey(_ key: Data, for stableVMID: String) throws { keys[stableVMID] = key }
    func deleteStateKey(for stableVMID: String) throws { keys[stableVMID] = nil }
}

final class VTPMImportedRecoveryCleanupTests: XCTestCase {
    func testCleanupRequiresMatchingPackageStateAndKey() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        let state = root.appendingPathComponent("state"), package = root.appendingPathComponent("recovery.json")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("state".utf8).write(to: state.appendingPathComponent("state.bin"))
        let store = CleanupRecoveryStore(), sourceKey = Data(repeating: 0x31, count: 32)
        store.keys["source"] = sourceKey
        let exported = try VTPMIdentityLifecycle(keyStore: store).exportRecovery(
            stableVMID: "source", stateDirectory: state, destination: package)
        store.keys["destination"] = Data(repeating: 0x99, count: 32)
        XCTAssertThrowsError(try VTPMIdentityLifecycle(keyStore: store).removeImportedRecovery(
            destinationStableVMID: "destination", stateDirectory: state,
            packageURL: package, recoveryCode: exported.recoveryCode))
        XCTAssertEqual(store.keys["destination"], Data(repeating: 0x99, count: 32))
        store.keys["destination"] = sourceKey
        try VTPMIdentityLifecycle(keyStore: store).removeImportedRecovery(
            destinationStableVMID: "destination", stateDirectory: state,
            packageURL: package, recoveryCode: exported.recoveryCode)
        XCTAssertNil(store.keys["destination"])
    }

    /// A state that booted since the export opens with the packaged key, but its key is in use.
    func testCleanupKeepsTheKeyOfAStateThatBootedSinceTheExport() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        let state = root.appendingPathComponent("state"), package = root.appendingPathComponent("recovery.json")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = Data(repeating: 0x31, count: 32), store = CleanupRecoveryStore()
        store.keys = ["source": key, "destination": key]
        func seal(_ byte: UInt8) throws { // the layout of tpm_state.rs; only the HMAC matters here
            let encrypted = Data(repeating: byte, count: 32), iv = Data(repeating: byte ^ 0xff, count: 32)
            let mac = Data(HMAC<SHA256>.authenticationCode(for: encrypted + iv, using: SymmetricKey(data: key)))
            let records = [(2, encrypted), (3, mac), (6, iv)].reduce(Data()) { $0 + [0, UInt8($1.0), 0, 0, 0, 32] + $1.1 }
            try (Data([2, 1, 0, 10, 0, 3, 0, 0, 0, UInt8(10 + records.count)]) + records)
                .write(to: state.appendingPathComponent("tpm2-00.permall"))
        }
        try seal(1)
        let lifecycle = VTPMIdentityLifecycle(keyStore: store)
        let exported = try lifecycle.exportRecovery(stableVMID: "source", stateDirectory: state, destination: package)
        try seal(2)
        XCTAssertEqual(try lifecycle.importedRecoveryKey(stateDirectory: state, packageURL: package,
                                                         recoveryCode: exported.recoveryCode), key)
        XCTAssertThrowsError(try lifecycle.removeImportedRecovery(destinationStableVMID: "destination",
            stateDirectory: state, packageURL: package, recoveryCode: exported.recoveryCode))
        XCTAssertEqual(store.keys["destination"], key)
    }
}
