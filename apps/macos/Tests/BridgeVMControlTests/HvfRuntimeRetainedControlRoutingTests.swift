import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfRuntimeRetainedControlRoutingTests: XCTestCase {
    func testMissingSelectedRuntimeRoutesToExactRetainedControl() throws {
        for state in HvfRuntimeWorkAdmissionFixture.states {
            for hasOtherRow in [false, true] {
                for proMode in [false, true] {
                    let f = try HvfRuntimeRetainedControlFixture()
                    defer { f.clean() }
                    let config = f.work.config("lost"), other = f.work.config("other")
                    f.work.save(config)
                    if hasOtherRow { f.work.save(other) }
                    let library = f.work.library()
                    library.selectedID = config.slug
                    library.proMode = proMode
                    let session = try f.work.runtime(config, in: library)
                    session.connectionState = state // Observed state only; no Start or attachment.
                    session.events = [.unknown("accepted runtime observation")]
                    session.lastHeartbeatAge = 9
                    let before = f.effects
                    try f.removeRegistration(config)
                    let bytes = try f.work.snapshot()

                    library.reload()
                    XCTAssertEqual(library.vms.count, hasOtherRow ? 1 : 0)
                    XCTAssertNotEqual(library.selectedID, config.slug)
                    // Construct the actual body even when the missing feature has produced no record.
                    let token = f.assertRuntimeRoute(session, config: config, in: library)
                    XCTAssertEqual(f.effects, before)
                    XCTAssertEqual(try f.work.snapshot(), bytes)
                    guard let token else { continue }
                    XCTAssertNotEqual(token, config.slug)
                    XCTAssertNotEqual(token, LibraryModel.firstRunImportSelectionID)
                    XCTAssertNotEqual(token, LibraryModel.hvfEngineSelectionID)
                    XCTAssertEqual(library.retainedControlRecords.count, 1)
                    XCTAssertEqual(session.connectionState, state)
                    XCTAssertEqual(session.events, [.unknown("accepted runtime observation")])
                    XCTAssertEqual(session.lastHeartbeatAge, 9)
                    library.reload()
                    XCTAssertEqual(f.assertRuntimeRoute(session, config: config, in: library), token)
                    XCTAssertEqual(library.retainedControlRecords.count, 1)
                    XCTAssertEqual(f.effects, before)
                    XCTAssertEqual(try f.work.snapshot(), bytes)
                }
            }
        }
    }

    func testMissingInstallRoutesThroughValidationAndQueuedCancellation() async throws {
        do {
            let f = try HvfRuntimeRetainedControlFixture()
            defer { f.clean() }
            let config = f.work.config(pending: true)
            f.work.save(config); f.work.saveRequest(config)
            let library = f.work.library()
            library.selectedID = config.slug
            var token: String?
            let session = try await f.withValidatingInstall(config, library: library) { session in
                XCTAssertEqual(session.stage, .validating)
                try f.removeRegistration(config)
                let bytes = try f.work.snapshot(), before = f.effects
                library.reload()
                token = f.assertInstallRoute(session, config: config, in: library)
                XCTAssertEqual(f.effects, before)
                session.cancel()
                XCTAssertTrue(session.isRunning)
                XCTAssertEqual(f.assertInstallRoute(session, config: config, in: library), token)
                XCTAssertEqual(try f.work.snapshot(), bytes)
            }
            XCTAssertEqual(session.stage, .cancelled)
            XCTAssertEqual(f.work.installJobCount, 0)
            guard let token else { return XCTFail("The captured install must have an exact selection token") }
            XCTAssertEqual(library.selectedID, token)
            XCTAssertEqual(f.assertInstallRoute(session, config: config, in: library), token)
            library.reload() // The ordinary store may prune; the terminal retained detail remains.
            XCTAssertEqual(f.assertInstallRoute(session, config: config, in: library), token)
            XCTAssertTrue(session.logLines.contains("Installation canceled by user."))
        }
        do {
            let f = try HvfRuntimeRetainedControlFixture(validator: .init())
            defer { f.clean() }
            let config = f.work.config(pending: true)
            f.work.save(config); f.work.saveRequest(config)
            let library = f.work.library()
            let session = f.work.install(config, in: library)
            let handle = session.start()
            XCTAssertNotNil(handle)
            if let handle { await handle.value }
            XCTAssertEqual(session.stage, .preparingSource)
            XCTAssertEqual(f.work.installJobCount, 1)
            library.selectedID = config.slug
            try f.removeRegistration(config)
            let bytes = try f.work.snapshot()
            library.reload()
            guard let token = f.assertInstallRoute(session, config: config, in: library) else { return }
            session.cancel()
            XCTAssertEqual(session.stage, .cancelling)
            XCTAssertTrue(session.isRunning)
            XCTAssertFalse(library.dismissRetainedControl(token))
            XCTAssertEqual(f.assertInstallRoute(session, config: config, in: library), token)
            XCTAssertEqual(f.work.installJobCount, 1)
            XCTAssertEqual(try f.work.snapshot(), bytes)
            // The queued guard is never executed; pending cancellation is not terminal completion.
        }
    }
}
