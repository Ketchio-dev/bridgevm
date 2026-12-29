import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfGamepadTests: XCTestCase {
    func testOnlyAnOptedInWindowsVMGetsTheGamepad() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        let saved = fixture.config()
        fixture.save(saved)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        func launchesWithGamepad(_ config: HvfEngineConfig) -> Bool {
            config.runnerArguments(manifestPath: "m", runnerPath: "r", firmwareCodePath: "f",
                                   probePath: "p").contains("--helper-gamepad")
        }
        XCTAssertFalse(launchesWithGamepad(session.config))
        XCTAssertTrue(session.applyGamepadToggle(true) == (true, nil))
        let enabled = library.latestConfiguration(for: saved)
        XCTAssertTrue(launchesWithGamepad(try XCTUnwrap(HvfEngineConfig.libraryVM(enabled, rootURL: fixture.root))))
        XCTAssertTrue(launchesWithGamepad(session.config))
        var linux = session.config
        linux.linuxGuest = true
        XCTAssertFalse(launchesWithGamepad(linux))
        XCTAssertTrue(session.applyGamepadToggle(false) == (false, nil))
        XCTAssertFalse(launchesWithGamepad(session.config))
        XCTAssertNil(library.latestConfiguration(for: saved).gamepadEnabled)
        XCTAssertEqual(HvfVMSettingsSheet.Destination.matches("controller"), [.hardware])
        XCTAssertTrue(HvfVMSettingsSheet.Destination.matches("controller", linux: true).isEmpty)
    }
}
