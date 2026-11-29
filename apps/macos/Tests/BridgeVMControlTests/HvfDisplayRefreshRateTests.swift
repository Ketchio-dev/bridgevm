import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfDisplayRefreshRateTests: XCTestCase {
    /// The 3D driver paces Windows at the refresh rate the virtio display's EDID offers, 120 Hz until
    /// now on every screen. A start reads the rate of the screen the VM window opens on instead.
    func testAStartReadsTheScreensRefreshRate() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let launch = try XCTUnwrap(HvfEngineConfig.libraryVM(library.latestConfiguration(for: saved),
            rootURL: library.rootURL, e2eHostDiagnosticStopAdmitted: library.e2eHostDiagnosticStopAdmitted))
        session.screenRefreshRate = { 144 }
        // Stands in for the launch: its refusal says which rate this start carries.
        session.guiStartWorker = { input in
            .init(result: .refused("fixture: \(input.config.displayRefreshHz.map(String.init) ?? "no") Hz"))
        }
        guard case let .accepted(ticket) = session.requestGUIStart(configuration: launch, microphone: nil) else {
            return XCTFail("the start was refused")
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while ticket.workerPending, ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(ticket.outcome, .refused("fixture: 144 Hz"))
        XCTAssertNil(ticket.configuration.displayRefreshHz, "the admitted configuration stays as saved")
    }

    /// Only 3D uses the rate. The 2D display keeps today's EDID: Windows keys its saved display
    /// settings by the EDID, and a large window on a fast screen would lose its preferred mode.
    func testOnlyA3DStartPassesTheRateToTheVMM() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let session = try XCTUnwrap(fixture.library(probe: probe).hvfRuntimeDetailSession(for: saved))
        func rate(_ config: HvfEngineConfig) -> String? {
            let args = config.runnerArguments(manifestPath: "m", runnerPath: "r", firmwareCodePath: "f",
                                              probePath: "p", ownedRuntime: true)
            return zip(args, args.dropFirst()).first { $0.0 == "--helper-display-refresh-hz" }?.1
        }
        var config = session.config
        config.displayRefreshHz = 75
        config.virtioGpu2d = true
        config.virtioGpu3d = false
        XCTAssertNil(rate(config), "2D")
        config.virtioGpu3d = true
        XCTAssertEqual(rate(config), "75", "3D")
    }
}
