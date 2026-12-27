import XCTest
@testable import BridgeVMControl

/// `tpm2-00.permall` files written by `StateDir::store` of crates/bridgevm-hvf/src/tpm_state.rs. The keys are not secret.
enum SealedVTPMState {
    static let key = Data((0..<32).map(UInt8.init))
    static let otherKey = Data(repeating: 7, count: 32)
    /// "first boot" and "after the next boot", both under `key`.
    static let first = Data(base64Encoded: "AgEACgAJAAAAfAACAAAAIGMLU496Jo/2AuKZElG629GCz2E+3VMqgyNTbjFDcLfZAAMAAAAgqXIt8EPPTj0PUrHAwoWcS0dcZtn7KERUz2uQs51rFmQABgAAACDImlTeyc/oPPDnBVqiHyQw3Py3l96TYluRfKfmBOpreg==")!
    static let later = Data(base64Encoded: "AgEACgAJAAAAfAACAAAAIP0A5UkEGsWtEXN1ihTxOPFCyH+pfMo4WFvaUgLX8/PFAAMAAAAgToEiE4014Cs3kQWZCBlOw8rWncfJmNE4Ja+Ff7eg5/MABgAAACBxHUkM8PtKq61hrJ+LhTkX/itja8ZW06IOD6ptM3K/7w==")!
    /// "another VM", under `otherKey`.
    static let other = Data(base64Encoded: "AgEACgAJAAAAfAACAAAAIG2Nzcq2PDUqpmMbVdn3It0I/omHz8emhsJPKUJgH7+ZAAMAAAAgA2Ec+3w+/r0HHF2XV8y4BYx+4SakXgc97NsK4KB/+CEABgAAACB86tfPF9QgmQeD2L4StO5xXrZu8zLwAK6uf4avYRu9ow==")!

    /// States the key must not be accepted for.
    static var refused: [(String, Data)] {
        func changed(_ offset: Int) -> Data { var file = later; file[offset] ^= 1; return file }
        // The HMAC covers the ciphertext and the IV as one run of bytes, so moving their border keeps it valid.
        var border = later
        border.replaceSubrange(10..<92, with: Data([0, 2, 0, 0, 0, 16]) + later[16..<32]
            + later[48..<86] + Data([0, 6, 0, 0, 0, 48]) + later[32..<48])
        return [("another VM's key", other), ("changed ciphertext", changed(16)), ("changed HMAC", changed(54)),
                ("changed IV", changed(92)), ("unknown version", changed(0)), ("moved border", border),
                ("cut short", Data(later.dropLast())), ("longer than its header says", later + Data([0])),
                ("header only", Data(later.prefix(10))), ("empty", Data()), ("not a state", Data("second".utf8))]
    }
}

final class FirstRunImportVTPMTests: XCTestCase {
    /// The VM was started again after its recovery package was exported, then imported on another Mac.
    func testAPackageFromBeforeTheLastBootImportsTheVM() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source"), package = root.appendingPathComponent("recovery.json")
        let code = root.appendingPathComponent("code.txt"), file = source.appendingPathComponent("tpm2-00.permall")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try SealedVTPMState.first.write(to: file)
        let store = VTPMDeletionTestKeyStore(); store.keys["source"] = SealedVTPMState.key
        let exported = try VTPMIdentityLifecycle(keyStore: store).exportRecovery(
            stableVMID: "source", stateDirectory: source, destination: package)
        store.keys = [:]
        try VTPMStateSecurity.createPrivateFile(Data(exported.recoveryCode.utf8), at: code)
        let inputs = FirstRunImport.Inputs(displayName: "Imported", diskPath: "disk", varsPath: "vars",
            vtpmStateDir: source.path, vtpmRecoveryPackagePath: package.path,
            vtpmRecoveryCodePath: code.path, memMiB: 4096, cpuCount: 4)
        func materialize(_ name: String) throws -> ImportedVTPMKeyCustody? {
            let destination = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            return try FirstRunImportVTPMRecovery.materialize(inputs, destinationStableVMID: "imported",
                destination: destination, fileManager: .default, keyStore: store)
        }

        for (index, (name, state)) in SealedVTPMState.refused.enumerated() {
            try state.write(to: file)
            for attempt in [{ try FirstRunImportVTPMRecovery.check(inputs, keyStore: store) },
                            { _ = try materialize("refused-\(index)") }] {
                XCTAssertThrowsError(try attempt(), name) {
                    guard case VTPMIdentityLifecycleError.invalidRecoveryPackage = $0 else { return XCTFail("\(name): \($0)") }
                }
            }
        }
        XCTAssertEqual(store.keys, [:])
        XCTAssertFalse(store.calls.contains("replace imported"), "no key is written before the proof")

        try SealedVTPMState.later.write(to: file)
        try FirstRunImportVTPMRecovery.check(inputs, keyStore: store)
        XCTAssertEqual(store.keys, [:], "the check writes nothing")
        let custody = try materialize("accepted")
        XCTAssertEqual(store.keys["imported"], SealedVTPMState.key)
        custody?.preserve()
    }
}
