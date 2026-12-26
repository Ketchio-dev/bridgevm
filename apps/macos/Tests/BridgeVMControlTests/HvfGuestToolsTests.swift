import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfGuestToolsTests: XCTestCase {
    func testDiscardedToolsStayInstalledOnlyThroughWindowsRestart() async throws {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        var vm = f.config("imported")
        vm.rollbackEnabled = true
        f.save(vm)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: vm))
        let fm = FileManager.default
        try fm.createDirectory(at: session.agentSeenMarker.deletingLastPathComponent(), withIntermediateDirectories: true)
        let image = try XCTUnwrap(HvfGuestTools.image(session.config))
        try Data([1]).write(to: image)
        session.connectionState = .booting
        session.handle(.unknown("BVGUESTTOOLS attached"))
        XCTAssertTrue(session.guestToolsActionText?.contains("Discard changes at shutdown") == true)
        session.noteAgentServiceStarted()
        XCTAssertFalse(fm.fileExists(atPath: session.agentSeenMarker.path))
        session.handle(.unknown("BVAGENT UPDATE ok from=earlier to=0123456789abcdef t=1"))
        XCTAssertTrue(session.agentUpdateNotice.text?.contains("temporary disk") == true)
        session.guestBootChanged()
        session.handle(.unknown("BVGUESTTOOLS attached"))
        XCTAssertNil(session.guestToolsMessage, "Restart keeps the temporary installation")
        var clock = 0.0
        session.ownedStartNow = { clock }
        session.refreshAgentSilence()
        clock += HvfAgentSilenceNotice.readyTimeout
        session.refreshAgentSilence()
        XCTAssertEqual(session.agentSilenceNotice.shown, .notConnected)
        XCTAssertTrue(session.offersGuestToolsInstall)
        session.prepareGuestTools() // Explicit repair uses the drive already attached.
        while session.guestToolsPreparing { await Task.yield() }
        XCTAssertTrue(session.guestToolsActionText?.contains("install.cmd") == true)

        session.markStopped()
        session.resetObservedRuntimeState(clearEvents: true)
        session.config.rollback = false
        XCTAssertEqual(HvfGuestTools.attachment(session.config), image.path)
        session.handle(.unknown("BVGUESTTOOLS attached"))
        XCTAssertEqual(session.guestToolsActionText, HvfGuestTools.attached)
        session.noteAgentServiceStarted()
        XCTAssertNil(HvfGuestTools.attachment(session.config))
        session.config.rollback = true
        session.noteAgentServiceStarted()
        XCTAssertTrue(fm.fileExists(atPath: session.agentSeenMarker.path), "Keep an earlier permanent installation")
    }

    func testReconnectionAfterTemporaryRepairRestoresOnlyAnExistingMarker() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        var vm = fixture.config("repair")
        vm.rollbackEnabled = true
        fixture.save(vm)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: vm))
        try FileManager.default.createDirectory(at: session.agentSeenMarker.deletingLastPathComponent(), withIntermediateDirectories: true)
        let image = try XCTUnwrap(HvfGuestTools.image(session.config))
        try Data([1]).write(to: image)
        try Data().write(to: session.agentSeenMarker)
        session.connectionState = .booting
        session.guestToolsDriveAttached = true
        session.prepareGuestTools()
        while session.guestToolsPreparing { await Task.yield() }
        XCTAssertEqual(HvfGuestTools.attachment(session.config), image.path, "The requested repair can attach")
        session.noteAgentServiceStarted()
        XCTAssertNil(HvfGuestTools.attachment(session.config), "The existing agent reconnected")
        session.prepareGuestTools()
        while session.guestToolsPreparing { await Task.yield() }
        // The repair was prepared, not yet attached to Windows when it suspended.
        session.guestToolsDriveAttached = false
        let state = HvfSuspend.stateURL(bundlePath: vm.bundlePath)
        try Data("saved".utf8).write(to: state)
        session.markStopped()
        XCTAssertNil(HvfGuestTools.attachment(session.config), "A resumed VM keeps its existing devices")
        session.guestToolsMessage = HvfGuestTools.attached // preparation finished after suspension
        XCTAssertTrue(session.guestToolsActionText?.contains("Resume") == true)
        try FileManager.default.removeItem(at: state)
        session.resetObservedRuntimeState(clearEvents: true)
        session.connectionState = .booting
        session.suspendReported("BVSUSPEND resumed ms=10 cpus=2")
        var now = 0.0
        session.ownedStartNow = { now }
        session.refreshAgentSilence()
        now += HvfAgentSilenceNotice.readyTimeout
        session.refreshAgentSilence()
        XCTAssertEqual(session.agentSilenceNotice.shown, .notConnected)
        XCTAssertTrue(session.showsGuestToolsStrip, "Show the prepared repair instead of generic restart advice")
        XCTAssertTrue(session.guestToolsActionText?.contains("outside the VM") == true)
        session.config.rollback = false
        XCTAssertEqual(session.guestToolsActionText, HvfGuestTools.nextStart)
        session.config.rollback = true
        session.noteAgentServiceStarted()
        XCTAssertNil(HvfGuestTools.attachment(session.config), "The same guest reconnected after Resume")
    }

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
