import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfOwnedRuntimeRetentionTests: XCTestCase {
    func testMissingProtocolCompletionBlocksReplacementAndPruneAfterRunnerExit() async throws {
        let run = try HvfOwnedRuntimeControllerTests.Fixture()
        defer { run.clean() }
        let f = run.base, session = f.session(), identity = run.controller.identity
        var factories = 0
        let store = HvfRuntimeSessionStore { _ in factories += 1; return session }
        let config = VMConfig(id: "retained-owned", name: "retained", displayName: "retained", backendKind: "hvf-engine",
            bootMode: "windows-hvf", bundlePath: f.root.appendingPathComponent("owned.bundle").path,
            runnerPath: "", launchSpecPath: "", handoffPath: "", sshKeyPath: "", sshUser: "", leasesPath: "",
            guestName: "owned", displayWidth: 1280, displayHeight: 720, installPending: false)
        XCTAssertTrue(store.session(for: config, libraryRoot: f.root) === session)
        run.bind(session)
        defer { run.controller.onChange = nil }
        try await run.exit()
        XCTAssertEqual(session.lastOwnedExit?.identity, identity)
        XCTAssertTrue(session.mayHaveOwnedWork)
        session.connectionState = .stopped // Presentation cannot erase retained ownership uncertainty.
        XCTAssertFalse(session.acceptStartConfiguration(f.config))
        XCTAssertFalse(session.attachIfStopped())
        XCTAssertTrue(store.isActive(slug: config.slug))
        store.reconcile(with: [])
        XCTAssertTrue(store.existingRecord(slug: config.slug)?.session === session)
        let retained = store.retainedControls(excludingSlugs: [])
        XCTAssertEqual(retained.count, 1)
        XCTAssertTrue(try XCTUnwrap(retained.first).isActive)
        XCTAssertTrue(store.session(for: config, libraryRoot: f.root) === session)
        XCTAssertEqual(factories, 1)
    }
}
