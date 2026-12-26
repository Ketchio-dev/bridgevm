import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfGuestToolsTests: XCTestCase {
    func testConnectionDuringPreparationKeepsTheAgentMarkerForTheNextBoot() async throws {
        for restart in [false, true] {
            try await checkConnection(restart: restart)
        }
    }

    func testRepairDoesNotForgetAReconnectionFollowedByRestart() async throws {
        try await checkConnection(restart: true, previouslyConnected: true)
    }

    private func checkConnection(restart: Bool, previouslyConnected: Bool = false) async throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        let vm = fixture.config("imported")
        fixture.save(vm)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: vm))
        let manager = FileManager.default
        try manager.createDirectory(at: session.agentSeenMarker.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: XCTUnwrap(HvfGuestTools.image(session.config)))
        session.connectionState = .booting
        session.guestToolsDriveAttached = true
        if previouslyConnected { try Data().write(to: session.agentSeenMarker) }
        session.guestToolsMessage = previouslyConnected ? nil : HvfGuestTools.attached
        session.prepareGuestTools()
        session.serviceStarted = true
        session.noteAgentServiceStarted()
        XCTAssertTrue(manager.fileExists(atPath: session.agentSeenMarker.path))
        if restart { session.guestBootChanged() }
        while session.guestToolsPreparing { await Task.yield() }
        XCTAssertNil(session.guestToolsMessage)
        XCTAssertTrue(manager.fileExists(atPath: session.agentSeenMarker.path))
        XCTAssertNil(HvfGuestTools.attachment(session.config), "A connected agent does not need another tools drive")
        if !restart { session.guestBootChanged() }
        XCTAssertFalse(session.offersGuestToolsInstall)
    }

    func testRestartDoesNotHideAnOngoingToolsDownload() throws {
        let session = HvfEngineSession(config: HvfEngineView.defaultConfig(), processIsRunning: { _ in false })
        session.connectionState = .booting
        session.guestToolsMessage = HvfGuestTools.failed
        session.guestToolsPreparing = true
        session.guestToolsDownloadPercent = 24
        session.guestBootChanged()
        XCTAssertTrue(session.offersGuestToolsInstall)
        XCTAssertTrue(session.showsGuestToolsStrip)
        XCTAssertEqual(session.guestToolsActionText, "Downloading Windows drivers… 24%")
        session.guestToolsDownloadPercent = 100
        XCTAssertEqual(session.guestToolsActionText, "Preparing Guest Tools…")
        session.serviceStarted = true
        XCTAssertFalse(session.showsGuestToolsStrip)
    }
}
