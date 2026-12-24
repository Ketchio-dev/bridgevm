import XCTest
@testable import BridgeVMControl

/// An import whose registration may be on disk keeps its files, in the library or on the drive the user chose.
final class HvfWindowsImportPublicationTests: XCTestCase {
    func testPublishedImportSurvivesDirectorySyncFailureInBothStorageLayouts() throws {
        try inBothLayouts { source, fixture, run in
            guard case .publishedButUnsynced(let config, let warning) = run(fixture.publishWithSyncFailure) else {
                return XCTFail("expected retained import with publication warning")
            }
            XCTAssertTrue(fixture.attemptedSync)
            XCTAssertFalse(warning.contains(HVFCreationPublicationFixture.privateFailureDetail))
            XCTAssertEqual(try JSONDecoder().decode(VMConfig.self, from: Data(contentsOf: fixture.registration(config))), config)
            try assertKept(config, fixture, source)
        }
    }

    func testAmbiguousRegistrationPreservesPreparedImportInBothStorageLayouts() throws {
        try inBothLayouts { source, fixture, run in
            guard case .failed(let message) = run(fixture.publishWithRenameRefusal) else { return XCTFail("expected a refusal") }
            XCTAssertTrue(message.contains("BridgeVM kept the files it prepared"), message)
            try assertKept(XCTUnwrap(fixture.capturedConfig), fixture, source)
        }
    }

    private typealias Publish = (VMConfig, URL) -> VMRegistrationCommitOutcome

    private func inBothLayouts(_ body: (FirstRunImportTransactionFixture, HVFCreationPublicationFixture,
                                        (@escaping Publish) -> FirstRunImportResult) throws -> Void) throws {
        let source = try FirstRunImportTransactionFixture()
        defer { source.remove() }
        for separateStorage in [true, false] {
            let fixture = try HVFCreationPublicationFixture(separateStorage: separateStorage)
            defer { fixture.remove() }
            var inputs = source.inputs("Published Import")
            inputs.storageDir = fixture.storage
            try body(source, fixture) {
                FirstRunImportWorker.run(inputs, libraryRoot: fixture.library,
                                         snapshotHelper: HvfMediaImportTestSupport.helper, publish: $0)
            }
        }
    }

    private func assertKept(_ config: VMConfig, _ fixture: HVFCreationPublicationFixture,
                            _ source: FirstRunImportTransactionFixture) throws {
        XCTAssertEqual(config.bundlePath, (fixture.storage ?? fixture.library).appendingPathComponent(config.slug + "/bundle").path)
        let layout = FirstRunImport.BundleLayout(bundleURL: URL(fileURLWithPath: config.bundlePath))
        XCTAssertEqual(try Data(contentsOf: layout.diskURL), try Data(contentsOf: source.disk))
        XCTAssertEqual(try Data(contentsOf: layout.varsURL), try Data(contentsOf: source.vars))
        try source.assertSources()
    }
}
