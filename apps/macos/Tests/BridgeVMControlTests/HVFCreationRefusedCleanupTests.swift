import XCTest
@testable import BridgeVMControl

final class HVFCreationRefusedCleanupTests: XCTestCase {
    func testMarkerFreePublicationFailureStillRollsBackBothHVFFactories() throws {
        let source = try FirstRunImportTransactionFixture()
        defer { source.remove() }
        for separateStorage in [true, false] {
            for importing in [true, false] {
                let fixture = try HVFCreationPublicationFixture(separateStorage: separateStorage)
                defer { fixture.remove() }
                let refuse: (VMConfig, URL) -> VMRegistrationCommitOutcome = { config, root in
                    fixture.capturedConfig = config
                    // The real save makes the library's folder before the write that fails.
                    return VMLibrary.createOutcome(config, rootURL: root) { _, _ in .notPublished(CocoaError(.fileWriteUnknown)) }
                }
                if importing {
                    var inputs = source.inputs("Refused Import")
                    inputs.storageDir = fixture.storage
                    guard case .failed = FirstRunImportWorker.run(inputs, libraryRoot: fixture.library,
                        snapshotHelper: HvfMediaImportTestSupport.helper, publish: refuse) else { return XCTFail("refused") }
                } else {
                    XCTAssertNil(VMLibrary.createWindowsHVFInstall(name: "Refused Install", isoPath: source.disk.path,
                        diskGiB: 64, injectViogpu3d: false, driverPackageDir: nil,
                        storageDir: fixture.storage, libraryRoot: fixture.library, publish: refuse))
                }
                try fixture.assertRolledBack()
                XCTAssertEqual(VMLibrary.scan(rootURL: fixture.library).issues.map(\.message), [], "no leftover to explain")
                try source.assertSources()
            }
        }
    }
}
