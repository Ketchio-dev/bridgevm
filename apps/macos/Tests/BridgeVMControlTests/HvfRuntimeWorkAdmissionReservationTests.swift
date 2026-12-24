import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfRuntimeWorkAdmissionReservationTests: XCTestCase {
    func testEveryFileReservationRejectsEachRuntimeEntryBeforeEffects() throws {
        for action in HvfRuntimeLibraryActionEntry.finalActions {
            for entry in HvfRuntimeWorkAdmissionEntry.allCases {
                let f = try HvfRuntimeWorkAdmissionFixture()
                defer { f.clean() }
                let config = f.config()
                f.save(config)
                let library = f.library()
                let session = try f.runtime(config, in: library)
                session.events = [.unknown("retained observation")]
                session.lastHeartbeatAge = 7
                guard f.reserve(action, config: config, in: library) else { continue }
                f.seedErrors(library)
                let bytes = try f.snapshot()

                f.assertRuntimeRefused(session, library: library,
                    reason: HvfRuntimeWorkAdmissionFixture.reservationReason, entries: [entry])

                f.assertFileErrors(library)
                XCTAssertEqual(f.queue.count, 1)
                XCTAssertEqual(try f.snapshot(), bytes)
            }
        }
    }

    func testEveryFileReservationRejectsInstallBeforeValidationOrHistoryReset() async throws {
        for action in HvfRuntimeLibraryActionEntry.finalActions {
            let f = try HvfRuntimeWorkAdmissionFixture()
            defer { f.clean() }
            let config = f.config(pending: true)
            f.save(config); f.saveRequest(config)
            let library = f.library()
            let session = f.install(config, in: library)
            session.cancel() // A real idle entry seeds an existing log without any process.
            guard f.reserve(action, config: config, in: library) else { continue }
            f.seedErrors(library)
            let bytes = try f.snapshot()

            await f.assertInstallRefused(session, library: library,
                reason: HvfRuntimeWorkAdmissionFixture.reservationReason)

            f.assertFileErrors(library)
            XCTAssertEqual(f.queue.count, 1)
            XCTAssertEqual(try f.snapshot(), bytes)
        }
    }
}
