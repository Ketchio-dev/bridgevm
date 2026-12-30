import SwiftUI
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfDurableDiskWritesTests: XCTestCase {
    private func ownedArguments(_ config: HvfEngineConfig) -> [String] {
        config.runnerArguments(manifestPath: "m", runnerPath: "r", firmwareCodePath: "f", probePath: "p")
    }

    /// Ordered flushes are the default; only the user's saved choice launches with durable ones.
    func testDurableDiskWritesAreOffUntilTheUserSavesThem() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        func caption() -> String? { HvfVMSettingsSheet(session: session).durableWritesToggle.caption }
        let ordered = "BridgeVM keeps writes in order. Windows can continue before changes reach your Mac’s disk. If your Mac loses power, you may lose about the last second of saved changes."
        let durable = "When Windows asks to save changes, it waits for your Mac to write them to disk. This reduces the risk of data loss if your Mac loses power, but saves can take longer."
        XCTAssertFalse(session.config.durableDiskWrites, "An absent key keeps ordered flushes")
        XCTAssertEqual(caption(), ordered)
        XCTAssertFalse(ownedArguments(session.config).contains("--nvme-durable-flush"))

        XCTAssertTrue(session.applyDurableDiskWritesToggle(true) == (true, nil))
        XCTAssertEqual(caption(), durable)
        let latest = library.latestConfiguration(for: saved)
        XCTAssertEqual(latest.durableDiskWritesEnabled, true)
        let launch = try XCTUnwrap(HvfEngineConfig.libraryVM(latest, rootURL: library.rootURL,
            e2eHostDiagnosticStopAdmitted: library.e2eHostDiagnosticStopAdmitted))
        XCTAssertTrue(ownedArguments(launch).contains("--nvme-durable-flush"))

        session.connectionState = .booting
        XCTAssertFalse(session.canChange(.saved))
        let refused = session.applyDurableDiskWritesToggle(false)
        XCTAssertTrue(refused.isOn)
        XCTAssertNotNil(refused.message)
        XCTAssertEqual(caption(), durable)
        session.connectionState = .stopped

        // Turning it off again restores the never-touched registration.
        XCTAssertTrue(session.applyDurableDiskWritesToggle(false) == (false, nil))
        XCTAssertEqual(caption(), ordered)
        XCTAssertNil(library.latestConfiguration(for: saved).durableDiskWritesEnabled)
    }
}
