import Foundation
import Security
import XCTest
@testable import BridgeVMControl

final class VTPMKeychainAccessTests: XCTestCase {
    func testTheBackendProbeNeverDeletesAnItemItDidNotAdd() throws {
        // A VM may be named like the probe account; a duplicate there is that VM's key.
        let fixture = VTPMKeychainFixture(); fixture.addStatuses = [errSecDuplicateItem]
        XCTAssertEqual(try fixture.store.stateKey(for: "bridgevm-entitlement-probe", allowCreation: false),
                       Data(repeating: 0x5a, count: 32))
        XCTAssertEqual(fixture.calls, ["add", "copy"])
    }

    func testAKeyStoredUnderTheOtherNormalizationFormIsFoundAndNotDuplicated() throws {
        // The keychain matches accounts byte for byte. A Korean VM ID can arrive composed
        // (vm.json, a copied library) while its key was created decomposed (directory name), or the reverse.
        let composed = "ISO 드라이버 검증".precomposedStringWithCanonicalMapping
        let decomposed = composed.decomposedStringWithCanonicalMapping
        XCTAssertNotEqual(Array(composed.utf8), Array(decomposed.utf8))
        let key = Data(repeating: 0x5a, count: 32)
        func accounts(_ fixture: VTPMKeychainFixture) -> [[UInt8]] {
            fixture.queries.compactMap { $0[kSecAttrAccount as String] as? String }
                .filter { $0 != "bridgevm-entitlement-probe" }.map { Array($0.utf8) }
        }
        for (asked, stored) in [(composed, decomposed), (decomposed, composed)] {
            let interactive = VTPMKeychainFixture(); interactive.reads = [(nil, errSecItemNotFound), (key, errSecSuccess)]
            XCTAssertEqual(try interactive.store.stateKey(for: asked, allowCreation: true), key)
            XCTAssertEqual(accounts(interactive), [Array(asked.utf8), Array(stored.utf8)])
            XCTAssertFalse(interactive.calls.contains("random"), "a second key was created")

            let deleting = VTPMKeychainFixture()
            try deleting.store.deleteStateKey(for: asked)
            XCTAssertEqual(accounts(deleting), [Array(asked.utf8), Array(stored.utf8)], "deleted under both forms")
        }
        // Neither form present: still a missing key, and an ASCII ID is looked up once.
        let missing = VTPMKeychainFixture(); missing.read = (nil, errSecItemNotFound)
        XCTAssertThrowsError(try missing.store.stateKey(for: composed, allowCreation: false)) {
            XCTAssertEqual($0 as? VTPMStateSecurityError, .missingKeyForExistingState)
        }
        XCTAssertEqual(VTPMExistingKeyLookup.forms("win11-typed"), ["win11-typed"])
    }

    @MainActor
    func testRuntimeReadsTheExistingKeyForALongKoreanLibraryID() throws {
        let library = try HvfRuntimeSessionStoreFixture()
        defer { library.clean() }
        let name = String(repeating: "한", count: 60)
        XCTAssertEqual(VMLibrary.normalizedVMName(name), name)
        // A filesystem enumeration can return this same VM's ID in decomposed form.
        let saved = library.config(name.decomposedStringWithCanonicalMapping)
        let runtime = try XCTUnwrap(HvfEngineConfig.libraryVM(saved, rootURL: library.root))
        XCTAssertGreaterThan(try XCTUnwrap(runtime.vtpmKeyID).utf8.count, 255)
        let keychain = VTPMKeychainFixture()
        let expected = Data(repeating: 0x5a, count: KeychainVTPMStateKeyStore.keyLength)
        try VTPMRuntimeKey.withKey(for: runtime, provider: keychain.store) { key in
            XCTAssertEqual(key, expected)
        }
        let account = try XCTUnwrap(keychain.queries.last?[kSecAttrAccount as String] as? String)
        XCTAssertEqual(Array(account.utf8), Array(name.utf8))
        XCTAssertThrowsError(try VTPMExistingKeyLookup.account(String(repeating: "한", count: 86)))
    }

    func testASecondOperationIsRefusedInsteadOfWaiting() throws {
        let fixture = VTPMKeychainFixture()
        let other = KeychainVTPMStateKeyStore(access: fixture.access)
        try fixture.access.exclusively {
            XCTAssertThrowsError(try other.stateKey(for: "vm", allowCreation: true)) { XCTAssertTrue($0 is VTPMKeychainBusy) }
        }
        XCTAssertTrue(fixture.calls.isEmpty)
    }

    func testInteractiveDuplicateWinnerAndReplacementSemanticsRemain() throws {
        let fixture = VTPMKeychainFixture()
        fixture.reads = [(nil, errSecItemNotFound), (Data(repeating: 7, count: 32), errSecSuccess)]
        fixture.addStatuses = [errSecSuccess, errSecDuplicateItem]
        XCTAssertEqual(try fixture.store.stateKey(for: "vm", allowCreation: true), Data(repeating: 7, count: 32))
        XCTAssertEqual(fixture.calls, ["add", "delete", "copy", "random", "add", "copy"])
        fixture.clearHistory(); fixture.updateStatus = errSecItemNotFound
        try fixture.store.replaceStateKey(Data(count: 32), for: "vm")
        try fixture.store.deleteStateKey(for: "vm")
        XCTAssertEqual(fixture.calls, ["update", "add", "delete"])
    }
}
