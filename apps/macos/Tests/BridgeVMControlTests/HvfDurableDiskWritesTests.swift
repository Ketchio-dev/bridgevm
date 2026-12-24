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
        let ordered = "Windows doesn’t wait, and its saved changes are stored on your Mac’s disk within about a second. If your Mac loses power, Windows may lose about the last second of saved changes, but its disk stays intact."
        let durable = "Each time Windows asks to save its changes, it waits until they’re stored on your Mac’s disk. This is safest if your Mac loses power, but can slow Windows down."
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
