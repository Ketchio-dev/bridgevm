import Foundation
import SwiftUI
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfDisplayDriverNoticeTests: XCTestCase {
    func testInstalledButUnboundDisplayShowsOneNoticePerRun() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        var saved = fixture.config("notice-unbound")
        saved.virtioDisplayDriverInstalled = true
        fixture.save(saved)
        let session = try XCTUnwrap(fixture.library(probe: probe).hvfRuntimeDetailSession(for: saved))
        session.connectionState = .connected(host: "guest")
        session.serviceStarted = true
        func report(_ field: String) {
            for event in BvAgentEvent.parse(lines: ["BVAGENT CMD DISPLAYMODE 1600 900 exit=0",
                "BVDISPLAY target=1600x900 before=1280x800 after=1280x800 \(field) result=-2",
                "BVAGENT END DISPLAYMODE 1600 900"]) { session.handle(event) }
        }
        report("")
        XCTAssertNil(session.displayDriverNotice, "Old agents leave the notice unchanged")
        report("virtio=found")
        XCTAssertNil(session.displayDriverNotice)
        report("virtio=none")
        XCTAssertEqual(session.displayDriverNotice, .unbound, "Installed flag plus virtio=none must explain the unbound driver")
        // As after restoring a snapshot from before the driver: only Device Manager was named.
        XCTAssertTrue(HvfDisplayDriverNotice.unbound.offersInstall)
        XCTAssertFalse(HvfDisplayDriverNotice.restart.offersInstall)
        XCTAssertEqual(HvfDisplayDriverNotice.unbound.text,
            "Windows has no driver for the new display adapter, so the desktop doesn’t resize with this window. Choose Install Driver to install it again.")
        report("")
        report("virtio=future")
        XCTAssertEqual(session.displayDriverNotice, .unbound, "Absent or unknown fields must not clear the notice")
        report("virtio=found")
        XCTAssertNil(session.displayDriverNotice, "A bound adapter must clear the earlier unbound notice")
        report("")
        report("virtio=future")
        XCTAssertNil(session.displayDriverNotice, "Absent or unknown fields must not recreate the notice")
        report("virtio=none")
        XCTAssertEqual(session.displayDriverNotice, .unbound)
        session.displayDriverUnboundDismissed = true
        report("virtio=found")
        report("virtio=none")
        XCTAssertNil(session.displayDriverNotice, "Recovery must not undo this run's dismissal")
        XCTAssertEqual(session.config.libraryContext?.config.virtioDisplayDriverInstalled, true)
        session.resetObservedRuntimeState(clearEvents: true)
        session.connectionState = .connected(host: "guest")
        session.serviceStarted = true
        XCTAssertNil(session.displayDriverNotice)
        report("virtio=none")
        XCTAssertEqual(session.displayDriverNotice, .unbound, "A new run may report its own failure")
    }

    func testReinstallRequiringRestartReplacesTheMissingDriverNotice() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        var saved = fixture.config("notice-reinstall")
        saved.virtioDisplayDriverInstalled = true
        fixture.save(saved)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        session.connectionState = .connected(host: "guest")
        session.serviceStarted = true
        for event in BvAgentEvent.parse(lines: ["BVAGENT CMD DISPLAYMODE 1600 900 exit=0",
            #"| BVDISPLAY target=1600x900 virtio=none before=1280x800 after=1280x800 primary=\\.\DISPLAY1 layout=none detached=none force=none result=-2"#,
            "BVAGENT END DISPLAYMODE 1600 900"]) { session.handle(event) }
        XCTAssertEqual(session.displayDriverNotice, .unbound)

        // pnputil reported 3010. Until Windows restarts, there needn't be any new display reply.
        let driver = HvfDisplayDriverInstall.Driver.viogpudo
        let outcome = await withCheckedContinuation { (done: CheckedContinuation<HvfDisplayDriverInstall.Outcome, Never>) in
            HvfDisplayDriverInstall.start(runner: { command, _ in
                if command == driver.prepareCommand { return ("BVDRIVER ready", 0) }
                if command == driver.launchCommand { return ("BVDRIVER started pid=7", 0) }
                XCTAssertEqual(command, driver.pollCommand)
                return ("BVDRIVER result=installed detail=Red Hat VirtIO GPU DOD controller status=OK; restart Windows to finish", 0)
            }, hardwareCursor: false, pollInterval: 0.01,
                onInstalled: { _ in HvfDisplayDriverFlag.record(session) }) { done.resume(returning: $0) }
        }
        defer { session.markStopped() }
        XCTAssertEqual(outcome.status, .installed)
        XCTAssertTrue(session.displayDriverRestartRequired)
        XCTAssertEqual(session.displayDriverNotice, .restart,
                       "The completed reinstall needs Restart Now, not another Install Driver offer.")
    }

    func testDriverInstalledFromSettingsShowsRestartAfterDismissingTheInstallOffer() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        let saved = fixture.config("dismissed-install-offer")
        fixture.save(saved)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        session.connectionState = .connected(host: "guest")
        session.serviceStarted = true
        defer { session.markStopped() }
        XCTAssertEqual(session.displayDriverNotice, .install)
        session.displayDriverNoticeDismissed = true
        XCTAssertNil(session.displayDriverNotice)

        // The Settings button uses this same completion after installing the driver.
        HvfDisplayDriverFlag.record(session)
        XCTAssertEqual(session.displayDriverNotice, .restart)
        session.displayDriverNoticeDismissed = true
        XCTAssertNil(session.displayDriverNotice, "The new restart notice is still dismissible")
    }

    func testDisplayAdapterFieldParser() {
        XCTAssertEqual(HvfDisplayDriverNotice.virtio(in: "BVDISPLAY target=1600x900 virtio=none result=-2"), .some(.none))
        XCTAssertEqual(HvfDisplayDriverNotice.virtio(in: "BVDISPLAY target=1600x900 virtio=found result=0"), .found)
        XCTAssertNil(HvfDisplayDriverNotice.virtio(in: "BVDISPLAY target=1600x900 result=0"))
        XCTAssertNil(HvfDisplayDriverNotice.virtio(in: "BVDISPLAY virtio=future"))
        XCTAssertNil(HvfDisplayDriverNotice.virtio(in: "unrelated virtio=none"))
    }

    func testUnboundReplyWithoutInstalledFlagChangesNothing() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config("notice-no-flag"); fixture.save(saved)
        let session = try XCTUnwrap(fixture.library(probe: probe).hvfRuntimeDetailSession(for: saved))
        session.connectionState = .connected(host: "guest")
        session.serviceStarted = true
        session.handle(.commandOutput(label: "DISPLAYMODE 1600 900", body: "BVDISPLAY virtio=none result=-2"))
        XCTAssertEqual(session.displayDriverNotice, .install)
        XCTAssertFalse(session.displayDriverUnbound)
    }

    func testReadyGuestWithoutDriverShowsInstall() {
        XCTAssertEqual(shown(), .install)
        XCTAssertEqual(shown(installed: nil), .install)
    }

    func testNonLibrarySessionNeverShowsNotice() {
        XCTAssertNil(shown(libraryBacked: false))
        XCTAssertNil(shown(libraryBacked: false, restartRequired: true))
        let session = HvfEngineSession(config: HvfEngineView.defaultConfig(), processIsRunning: { _ in false })
        session.connectionState = .connected(host: "guest")
        session.serviceStarted = true
        XCTAssertNil(session.config.libraryContext)
        XCTAssertTrue(HvfDisplayDriverInstall.agentReady(session))
        XCTAssertNil(session.displayDriverNotice)
        session.displayDriverRestartRequired = true
        XCTAssertNil(session.displayDriverNotice)
    }

    func testSavedDriverHidesTheInstallOfferButNotAPendingRestart() {
        XCTAssertNil(shown(installed: true))
        XCTAssertEqual(shown(installed: true, restartRequired: true), .restart)
    }

    func testAgentNotReadyHidesNotice() {
        XCTAssertNil(shown(agentReady: false))
        XCTAssertNil(shown(agentReady: false, restartRequired: true))
    }

    func testExperimental3DDoesNotNeedThe2DDriver() {
        XCTAssertNil(shown(experimental3D: true))
    }

    func testDismissalHidesBothStates() {
        XCTAssertNil(shown(dismissed: true))
        XCTAssertNil(shown(dismissed: true, restartRequired: true))
    }

    func testInstalledAndStagedSwitchToRestartThroughExistingInstallPath() async throws {
        for status in ["installed", "staged", "failed"] {
            let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
            defer { fixture.clean() }
            let saved = fixture.config("notice-\(status)"); fixture.save(saved)
            let library = fixture.library(probe: probe)
            let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
            session.connectionState = .connected(host: "guest")
            session.serviceStarted = true
            XCTAssertEqual(session.displayDriverNotice, .install)
            _ = await withCheckedContinuation { (done: CheckedContinuation<HvfDisplayDriverInstall.Outcome, Never>) in
                HvfDisplayDriverInstall.start(runner: { _, _ in ("BVDRIVER result=\(status) detail=x", 0) },
                    onInstalled: { _ in HvfDisplayDriverFlag.record(session) }) { done.resume(returning: $0) }
            }
            XCTAssertEqual(session.displayDriverNotice, status == "failed" ? .install : .restart)
            session.displayDriverNoticeDismissed = true
            XCTAssertNil(session.displayDriverNotice)
            session.markStopped()
            XCTAssertTrue(session.displayDriverNoticeDismissed, "Stopping must not undo this app session's dismissal")
            XCTAssertFalse(session.displayDriverRestartRequired)
        }
    }

    /// Synthetic runner protocol with a real retained shell, not a Windows or GUI test.
    func testRestartWaitsForGracefulStopAndReapBeforeStartingWithTheSavedDevice() async throws {
        let owned = try HvfOwnedRuntimeControllerTests.Fixture()
        defer { owned.clean() }
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config("notice-restart"); fixture.save(saved)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        session.guiStartWorker = { input in
            XCTAssertEqual(input.policy, .requireNew)
            XCTAssertTrue(input.config.virtioGpu2d)
            return HvfGUIStartWorkerOutput(result: .refused("fixture: launch suppressed"))
        }
        session.process = owned.process
        session.ownedProcessIdentity = owned.controller.identity
        session.ownedController = owned.controller
        let token = owned.controller.identity.token
        owned.controller.onChange = { [weak session] in session?.ownedRuntimeChanged(token: token) }
        owned.controller.receive(.message(try owned.event("ready", sequence: 1)))
        owned.controller.guestServiceReady()
        HvfDisplayDriverFlag.record(session)

        let restart = try XCTUnwrap(session.restartForDisplayDriver())
        let deadline = Date().addingTimeInterval(2)
        while owned.controller.operation == nil, Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let ctl = URL(fileURLWithPath: owned.base.config.ctlFilePath)
        while (try? String(contentsOf: ctl, encoding: .utf8))?.contains("shutdown.exe /s /t 0") != true,
              Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(try String(contentsOf: ctl, encoding: .utf8), "shutdown.exe /s /t 0\n")
        XCTAssertNil(session.guiStartOperation, "Never start while Windows is shutting down")
        XCTAssertNil(session.restartForDisplayDriver(), "Do not queue another restart")
        owned.controller.receive(.message(try owned.event("complete-not-admitted", sequence: 2, success: true)))
        try await owned.exit()
        XCTAssertNil(session.guiStartOperation, "Process exit alone is not full cleanup")
        owned.controller.receive(.eof)
        await restart.value
        let start = try XCTUnwrap(session.guiStartOperation)
        XCTAssertTrue(start.configuration.virtioGpu2d)
        XCTAssertEqual(start.configuration.libraryContext?.config.virtioDisplayDriverInstalled, true)
        XCTAssertFalse(session.displayDriverRestarting)
        // Let the injected no-launch worker finish before fixture cleanup.
        while session.hasPendingGUIStart { try await Task.sleep(nanoseconds: 5_000_000) }
    }

    /// requestGUIStart refuses while any Settings sheet for the VM is open, so Restart Now shut Windows
    /// down and left it off with nothing said. Open before: nothing stops. Opened during the shutdown: the
    /// stopped window says why Windows didn't come back.
    /// "Close Settings, then choose Restart Now." is a hint for a running VM. Shutting Windows down from its
    /// Start menu instead left it under the stopped VM, shown as a failure ("Needs attention") until the next start.
    func testWindowsShutDownAfterTheCloseSettingsHintIsNotAFailure() async throws {
        let owned = try HvfOwnedRuntimeControllerTests.Fixture()
        defer { owned.clean() }
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config("notice-guest-off"); fixture.save(saved)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        session.process = owned.process
        session.ownedProcessIdentity = owned.controller.identity
        session.ownedController = owned.controller
        let token = owned.controller.identity.token
        owned.controller.onChange = { [weak session] in session?.ownedRuntimeChanged(token: token) }
        owned.controller.receive(.message(try owned.event("ready", sequence: 1)))
        owned.controller.guestServiceReady()
        HvfDisplayDriverFlag.record(session)
        session.openSettingsSheets.insert(ObjectIdentifier(owned))
        XCTAssertNil(session.restartForDisplayDriver())
        XCTAssertEqual(session.displayDriverRestartNote, "Close Settings, then choose Restart Now.")
        session.openSettingsSheets.removeAll()
        // Windows shut down from its Start menu: no Stop from the app.
        owned.controller.receive(.message(try owned.event("complete-not-admitted", sequence: 2, success: true)))
        try await owned.exit()
        owned.controller.receive(.eof)
        XCTAssertEqual(session.connectionState, .stopped)
        XCTAssertNil(session.runtimeFailureText, "a shutdown is not a failure")
    }

    func testRestartNowWithSettingsOpenKeepsWindowsOnOrSaysWhyItStayedOff() async throws {
        for openedDuringShutdown in [false, true] {
            let owned = try HvfOwnedRuntimeControllerTests.Fixture()
            defer { owned.clean() }
            let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
            defer { fixture.clean() }
            let saved = fixture.config("notice-restart-settings"); fixture.save(saved)
            let library = fixture.library(probe: probe)
            let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
            session.guiStartWorker = { _ in HvfGUIStartWorkerOutput(result: .refused("fixture: launch suppressed")) }
            session.process = owned.process
            session.ownedProcessIdentity = owned.controller.identity
            session.ownedController = owned.controller
            let token = owned.controller.identity.token
            owned.controller.onChange = { [weak session] in session?.ownedRuntimeChanged(token: token) }
            owned.controller.receive(.message(try owned.event("ready", sequence: 1)))
            owned.controller.guestServiceReady()
            HvfDisplayDriverFlag.record(session)
            let sheet = ObjectIdentifier(owned)

            if !openedDuringShutdown {
                session.openSettingsSheets.insert(sheet)
                XCTAssertNil(session.restartForDisplayDriver())
                XCTAssertEqual(session.displayDriverRestartNote, "Close Settings, then choose Restart Now.")
                XCTAssertNil(owned.controller.operation, "Windows keeps running")
                XCTAssertFalse(session.displayDriverRestarting)
                continue
            }
            let restart = try XCTUnwrap(session.restartForDisplayDriver())
            XCTAssertNil(session.displayDriverRestartNote)
            let deadline = Date().addingTimeInterval(2)
            while owned.controller.operation == nil, Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
            session.openSettingsSheets.insert(sheet)
            owned.controller.receive(.message(try owned.event("complete-not-admitted", sequence: 2, success: true)))
            try await owned.exit()
            owned.controller.receive(.eof)
            await restart.value
            XCTAssertNil(session.guiStartOperation)
            let expected = "Windows shut down for the display driver but didn’t start again. Close Settings before starting Windows."
            XCTAssertEqual(session.displayDriverRestartNote, expected)
            XCTAssertEqual(session.runtimeFailureText, expected, "the stopped window shows it")
        }
    }

    /// A disk that has viogpu3d keeps it over viogpudo (live, v0.1.2). The outcome tells the user to
    /// choose Remove 3D Driver, so the notice and Settings show that button under it, also in builds
    /// without the 3D stack, whose Settings › Display has no 3D controls.
    func testKept3DDriverOutcomeOffersRemove3DDriver() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        let saved = fixture.config("notice-kept-3d"); fixture.save(saved)
        let session = try XCTUnwrap(fixture.library().hvfRuntimeDetailSession(for: saved))
        XCTAssertFalse(HvfGraphics3DSetting.isShown(session))
        guard case let .finished(kept) = HvfDisplayDriverInstall.progress(output: "BVDRIVER result=kept detail=VioGpu3D; pnputil exit 259", code: 0)
        else { return XCTFail("a result line finishes the install") }
        for compact in [true, false] {
            var body = ""
            dump(HvfDisplayDriverInstallButton(session: session, onInstalled: { _ in }, compact: compact, outcome: kept).body, to: &body)
            XCTAssertTrue(body.contains(kept.message), "compact \(compact)")
            XCTAssertTrue(body.contains("\"Remove 3D Driver\""), "compact \(compact)")
        }
    }

    private func shown(libraryBacked: Bool = true, agentReady: Bool = true, installed: Bool? = false,
                       experimental3D: Bool = false, dismissed: Bool = false, restartRequired: Bool = false) -> HvfDisplayDriverNotice? {
        HvfDisplayDriverNotice.shown(libraryBacked: libraryBacked, agentReady: agentReady, installed: installed,
            experimental3D: experimental3D, dismissed: dismissed, restartRequired: restartRequired)
    }
}
