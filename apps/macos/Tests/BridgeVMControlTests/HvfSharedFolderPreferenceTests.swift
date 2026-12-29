import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfSharedFolderPreferenceTests: XCTestCase {
    func testDefaultFolderIsLazyAndPerVM() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        var first = fixture.config()
        first.enableNewWindowsShare(otherRegistrations: [], home: fixture.root)
        var second = first; second.id = first.slug + "-2"
        second.enableNewWindowsShare(otherRegistrations: [first], home: fixture.root)
        XCTAssertNotEqual(first.sharedFolderHostPath, second.sharedFolderHostPath)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(first.sharedFolderHostPath)))
        let config = try XCTUnwrap(HvfEngineConfig.libraryVM(first, rootURL: fixture.root))
        var warnings: [String] = []
        let launch = config.preparingSharedFolder { warnings.append($0) }
        XCTAssertEqual(launch.shareHostDir, first.sharedFolderHostPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(first.sharedFolderHostPath)))
        XCTAssertTrue(warnings.isEmpty)
    }

    func testExistingVMOpensItsOriginalDefaultShare() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        var saved = fixture.config()
        let original = fixture.root.appendingPathComponent("BridgeVM 공유/Windows")
        saved.sharedFolderHostPath = original.path
        saved.sharedFolderGuestPath = "C:\\bridgevm-share"
        saved.createSharedFolderOnStart = true
        fixture.save(saved)
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
        let note = original.appendingPathComponent("notes.txt")
        try Data("saved Windows file".utf8).write(to: note)

        let reopened = try XCTUnwrap(VMLibrary.scan(rootURL: fixture.root).configs.first)
        let launch = try XCTUnwrap(HvfEngineConfig.libraryVM(reopened, rootURL: fixture.root))
            .preparingSharedFolder { XCTFail($0) }
        XCTAssertEqual(launch.shareHostDir, original.path)
        XCTAssertEqual(try Data(contentsOf: note), Data("saved Windows file".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("BridgeVM Shared Folders").path))
    }

    func testUnavailableShareDisablesOnlyLaunchAndShowsOneSentence() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        let obstruction = fixture.root.appendingPathComponent("not-a-directory")
        try Data("file".utf8).write(to: obstruction)
        for path in [obstruction.path, obstruction.appendingPathComponent("share").path] {
            var saved = fixture.config()
            saved.sharedFolderHostPath = path; saved.sharedFolderGuestPath = "C:\\bridgevm-share"
            saved.createSharedFolderOnStart = path != obstruction.path
            fixture.save(saved)
            let before = try Data(contentsOf: fixture.registration(saved))
            let config = try XCTUnwrap(HvfEngineConfig.libraryVM(saved, rootURL: fixture.root))
            var warnings: [String] = []
            let launch = config.preparingSharedFolder { warnings.append($0) }
            XCTAssertNil(launch.shareHostDir); XCTAssertNil(launch.shareGuestDir)
            XCTAssertFalse(launch.readiness(repoRoot: fixture.root).launchBlockers.contains { $0.code.hasPrefix("share-") })
            XCTAssertEqual(warnings, [HvfEngineConfig.shareUnavailableMessage])
            XCTAssertEqual(config.libraryContext?.config.sharedFolderHostPath, path)
            XCTAssertEqual(try Data(contentsOf: fixture.registration(saved)), before)
            let notice = HvfShareRootNotice()
            if let warning = warnings.first {
                notice.consume(.unknown(warning))
                XCTAssertEqual(notice.displayed?.text, warning)
            }
        }
    }

    private func drain(_ pending: @MainActor () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while pending(), ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertFalse(pending())
    }

    private func chosenFolder(_ fixture: HvfRuntimeSessionStoreFixture) throws -> HvfSharedFolderSelection {
        let folder = fixture.root.appendingPathComponent("chosen-share", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return HvfSharedFolderSelection(hostPath: folder.path, guestPath: "C:\\bridgevm-share")
    }

    func testShowInFinderRevealsOnlyTheSavedShareWhileEditingIsLocked() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        let folder = try chosenFolder(fixture)
        for linux in [false, true] {
            var saved = fixture.config()
            if linux { saved.bootMode = HvfLinuxGuest.bootMode }
            saved.sharedFolderHostPath = folder.hostPath
            saved.sharedFolderGuestPath = linux ? HvfLinuxGuest.sharedFolderPath : folder.guestPath
            let config = try XCTUnwrap(HvfEngineConfig.libraryVM(saved, rootURL: fixture.root))
            let session = HvfEngineSession(config: config, repoRoot: fixture.root)
            var revealed: [URL] = []
            session.revealInFinder = { revealed.append($0) }
            session.connectionState = .connected(host: "fixture")
            defer { session.connectionState = .stopped }
            func settings(_ path: String, enabled: Bool = true) -> HvfSharedFolderSettings {
                HvfSharedFolderSettings(session: session, enabled: .constant(enabled),
                    hostDir: .constant(path), guestDir: .constant(session.defaultShareGuestDir),
                    toWindowsOnly: .constant(false), commit: { XCTFail("Showing a folder must not commit edits") })
            }
            let sharing = settings(folder.hostPath)
            XCTAssertTrue(sharing.isDisabled)
            XCTAssertEqual(sharing.savedHostPath, folder.hostPath)
            XCTAssertNil(sharing.revealSharedFolder())
            XCTAssertNil(settings(folder.hostPath, enabled: false).savedHostPath)
            let draft = settings(fixture.root.path)
            XCTAssertNil(draft.savedHostPath)
            XCTAssertNotNil(draft.revealSharedFolder())
            XCTAssertEqual(revealed, [URL(fileURLWithPath: folder.hostPath, isDirectory: true)])
            XCTAssertEqual(session.config, config)
        }
    }

    func testShowInFinderReportsMissingOrReplacedFolderWithoutCreatingIt() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        var saved = fixture.config()
        saved.enableNewWindowsShare(otherRegistrations: [], home: fixture.root)
        let folder = try XCTUnwrap(saved.sharedFolder)
        let config = try XCTUnwrap(HvfEngineConfig.libraryVM(saved, rootURL: fixture.root))
        let session = HvfEngineSession(config: config, repoRoot: fixture.root)
        session.revealInFinder = { _ in XCTFail("Not a directory") }
        let sharing = HvfSharedFolderSettings(session: session, enabled: .constant(true),
            hostDir: .constant(folder.hostPath), guestDir: .constant(folder.guestPath), toWindowsOnly: .constant(false))
        XCTAssertTrue(sharing.caption.contains("files already in the Windows folder are copied to it"))
        let url = URL(fileURLWithPath: folder.hostPath)
        XCTAssertTrue(try XCTUnwrap(sharing.revealSharedFolder()).contains(url.lastPathComponent))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("file".utf8).write(to: url)
        XCTAssertNotNil(sharing.revealSharedFolder())
        XCTAssertEqual(try Data(contentsOf: url), Data("file".utf8))
        XCTAssertEqual(session.config, config)
    }

    private func value(after flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    /// Baseline on 0b2c7191: the share was view state only and HvfLibraryLaunchContext built
    /// every dashboard/CLI/relaunch config with shareHostDir: nil, silently dropping it.
    func testChosenFolderIsSavedAndDashboardStartSharesIt() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let selection = try chosenFolder(fixture)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))

        let result = session.applySharedFolderSelection(selection)
        XCTAssertEqual(result.selection, selection); XCTAssertNil(result.message)
        let latest = library.latestConfiguration(for: saved)
        XCTAssertEqual(latest.sharedFolderHostPath, selection.hostPath)
        XCTAssertEqual(latest.sharedFolderGuestPath, selection.guestPath)
        XCTAssertTrue(library.hvfRuntimeDetailSession(for: saved) === session, "Rebound, not replaced")
        XCTAssertEqual(session.config.shareHostDir, selection.hostPath)
        XCTAssertEqual(session.config.shareGuestDir, selection.guestPath)
        session.guiStartWorker = { _ in HvfGUIStartWorkerOutput(result: .refused("fixture: launch suppressed")) }

        // Exactly LibraryDashboardPrimaryAction.perform(config:model:library:), minus the AppKit window.
        let launch = try XCTUnwrap(HvfEngineConfig.libraryVM(latest, rootURL: library.rootURL,
            e2eHostDiagnosticStopAdmitted: library.e2eHostDiagnosticStopAdmitted))
        guard case let .accepted(ticket) = session.requestGUIStart(configuration: launch) else {
            return XCTFail("dashboard start refused")
        }
        let arguments = ticket.configuration.runnerArguments(
            manifestPath: "m", runnerPath: "r", firmwareCodePath: "f", probePath: "p")
        XCTAssertEqual(value(after: "--agent-share-host", in: arguments), selection.hostPath)
        XCTAssertEqual(value(after: "--agent-share-guest", in: arguments), selection.guestPath)
        try await drain { session.hasPendingGUIStart }
    }

    func testNativeCLIStartIsAdmittedWithSavedShare() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let selection = try chosenFolder(fixture)
        let library = fixture.library(probe: probe)
        XCTAssertNil(try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved)).saveSharedFolderPreference(selection))
        let current = library.latestConfiguration(for: saved)
        XCTAssertEqual(current.sharedFolder, selection)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: current))
        XCTAssertEqual(HvfEngineConfig.libraryVM(current, rootURL: library.rootURL,
            e2eHostDiagnosticStopAdmitted: library.e2eHostDiagnosticStopAdmitted), session.config)
        session.guiStartWorker = { _ in .init(result: .failed(.processLaunch, "fixture")) }
        let result = library.requestCLIStart(vmID: current.slug)
        guard case let .accepted(ticket, _) = result else { return XCTFail("CLI start refused: \(result)") }
        let arguments = ticket.configuration.runnerArguments(manifestPath: "m", runnerPath: "r",
            firmwareCodePath: "f", probePath: "p")
        XCTAssertEqual(value(after: "--agent-share-host", in: arguments), selection.hostPath)
        XCTAssertEqual(value(after: "--agent-share-guest", in: arguments), selection.guestPath)
        try await drain { ticket.workerPending }
    }

    /// Existing registrations without a selection are never migrated.
    func testRegistrationWithoutSelectionNeverShares() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let bytes = try Data(contentsOf: fixture.registration(saved))
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("sharedFolder"), "nil is not written")
        let decoded = try JSONDecoder().decode(VMConfig.self, from: bytes)
        XCTAssertNil(decoded.sharedFolder)
        let launch = try XCTUnwrap(HvfEngineConfig.libraryVM(decoded, rootURL: fixture.root))
        XCTAssertNil(launch.shareHostDir); XCTAssertNil(launch.shareGuestDir)
        let library = fixture.library()
        XCTAssertNil(try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved)).config.shareHostDir)
    }

    func testLinuxNamesTheMissingMacFolderWithoutPromisingSync() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        var saved = fixture.config("fedora")
        saved.bootMode = HvfLinuxGuest.bootMode
        saved.sharedFolderHostPath = fixture.root.appendingPathComponent("Windows Projects").path
        saved.sharedFolderGuestPath = HvfLinuxGuest.sharedFolderPath
        fixture.save(saved)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        session.resetObservedRuntimeState(clearEvents: true)
        let missing = "Linux can’t read the shared folder “Windows Projects”."
        XCTAssertEqual(session.sharedFolderNotice?.text, missing)
        session.append(.unknown("BVAGENT SHARE root-state ready"))
        XCTAssertNil(session.sharedFolderNotice)
        session.append(.unknown("BVAGENT SHARE root-state blocked"))
        XCTAssertEqual(session.sharedFolderNotice?.text, missing)
        let help = try XCTUnwrap(session.sharedFolderNotice).help
        XCTAssertTrue(help.contains("Reconnect"))
        XCTAssertTrue(help.contains("/media/Mac"))
        XCTAssertTrue(help.contains("file you had open before the VM was suspended"))
        XCTAssertTrue(help.contains("close and reopen it"))
        session.append(.unknown("BVAGENT SHARE root-state ready"))
        XCTAssertNil(session.sharedFolderNotice)

        // An open file can still return ESTALE after the root comes back.
        func report(_ state: String) {
            for event in BvAgentEvent.parse(lines: ["BVAGENT SHARE open-files " + state]) { session.handle(event) }
        }
        report("stale")
        XCTAssertTrue(try XCTUnwrap(session.sharedFolderNotice).text.contains("reopen"))
        session.append(.unknown("BVAGENT SHARE root-state blocked"))
        XCTAssertEqual(session.sharedFolderNotice?.text, missing)
        session.append(.unknown("BVAGENT SHARE root-state ready"))
        XCTAssertTrue(try XCTUnwrap(session.sharedFolderNotice).text.contains("reopen"))
        report("closed")
        XCTAssertNil(session.sharedFolderNotice)
    }

    /// A relaunched app shares the saved folder. One that has since gone (an unplugged drive) no longer
    /// blocks Start (6ebec8d0 refused it, `share-invalid`): the VM starts with that same folder, which
    /// the runtime shares once it appears, and the notice names it until the folder is back.
    func testRelaunchKeepsSavedFolderAndAMissingFolderStartsWithItAndANotice() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let selection = try chosenFolder(fixture)
        let first = fixture.library(probe: probe)
        XCTAssertNil(try XCTUnwrap(first.hvfRuntimeDetailSession(for: saved)).saveSharedFolderPreference(selection))
        XCTAssertEqual(first.latestConfiguration(for: saved).sharedFolder, selection)
        let relaunched = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(relaunched.hvfRuntimeDetailSession(for: saved))
        XCTAssertEqual(session.config.shareHostDir, selection.hostPath)
        XCTAssertFalse(session.config.readiness(repoRoot: fixture.root).launchBlockers.map(\.code).contains("share-invalid"))

        try FileManager.default.removeItem(atPath: selection.hostPath)
        let launch = try XCTUnwrap(HvfEngineConfig.libraryVM(relaunched.latestConfiguration(for: saved), rootURL: fixture.root))
        XCTAssertEqual(launch.shareHostDir, selection.hostPath, "Never another folder, never silently dropped")
        let codes = launch.readiness(repoRoot: fixture.root).launchBlockers.map(\.code)
        XCTAssertFalse(codes.contains { $0.hasPrefix("share-") }, "\(codes)")
        let arguments = launch.runnerArguments(manifestPath: "m", runnerPath: "r", firmwareCodePath: "f",
            probePath: "p")
        XCTAssertEqual(value(after: "--agent-share-host", in: arguments), selection.hostPath)
        XCTAssertEqual(value(after: "--agent-share-guest", in: arguments), selection.guestPath)

        let missing = "The shared folder “chosen-share” was unavailable when Windows started."
        session.resetObservedRuntimeState(clearEvents: true) // what every start and attach does first
        XCTAssertEqual(session.shareRootNotice.displayed?.text, missing)
        XCTAssertEqual(session.shareRootNotice.displayed?.help, "Reconnect the folder to your Mac. Sharing will resume automatically.")
        session.append(.unknown("BVAGENT SHARE root-state blocked")) // the runtime reports the missing root at once
        XCTAssertEqual(session.shareRootNotice.displayed?.text, missing)
        try FileManager.default.createDirectory(atPath: selection.hostPath, withIntermediateDirectories: false)
        session.append(.unknown("BVAGENT SHARE root-state ready"))
        XCTAssertNil(session.shareRootNotice.displayed, "the runtime shares the folder")

        var incomplete = relaunched.latestConfiguration(for: saved); incomplete.sharedFolderGuestPath = nil
        XCTAssertNil(incomplete.sharedFolder)
        let partial = try XCTUnwrap(HvfEngineConfig.libraryVM(incomplete, rootURL: fixture.root))
        XCTAssertTrue(partial.readiness(repoRoot: fixture.root).launchBlockers.map(\.code).contains("share-invalid"))
    }
}
