import SwiftUI
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfVMSettingsDraftTests: XCTestCase {
    func testRenamePersistsOnTheExistingRegistrationAndPreservesLaunchIdentity() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        let original = fixture.config("windows-work"), other = fixture.config("windows-personal")
        fixture.save(original)
        fixture.save(other)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        library.selectedID = original.slug
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: original))
        let before = session.config
        let display = HvfDisplayWindowController(session: session, title: original.name)
        defer { display.window?.close() }
        let draft = HvfVMSettingsDraft(session: session)
        let untouchedDraft = HvfVMSettingsDraft(session: session)
        let editedDraft = HvfVMSettingsDraft(session: session)
        editedDraft.name = other.name
        // This is a display label. It can exceed the byte budget for a new directory name.
        let newName = String(repeating: "한", count: 75)
        draft.name = "  \(newName)  "
        XCTAssertTrue(draft.finish())
        XCTAssertTrue(untouchedDraft.finish(), "Closing another window must not revert the name")
        var expected = original
        expected.name = newName
        expected.displayName = newName
        let reopened = try NativeLibraryReader.readConfig(rootURL: fixture.root, id: original.slug)
        XCTAssertEqual(reopened, expected)
        XCTAssertEqual(library.latestConfiguration(for: original), expected)
        XCTAssertEqual(library.selectedID, original.slug)
        XCTAssertTrue(library.hvfRuntimeSessions.owns(session, for: expected))
        XCTAssertEqual(session.config.libraryContext?.config, expected)
        XCTAssertEqual(display.window?.title, newName)
        XCTAssertEqual(session.config.vtpmKeyID, before.vtpmKeyID)
        XCTAssertEqual(session.config.vtpmStateDir, before.vtpmStateDir)
        XCTAssertEqual(session.config.targetDiskPath, before.targetDiskPath)
        XCTAssertEqual(session.config.uefiVarsPath, before.uefiVarsPath)
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: fixture.root, id: other.slug), other)
        XCTAssertEqual(untouchedDraft.name, newName)
        XCTAssertFalse(editedDraft.finish(), "Closing a stale draft must not overwrite the other window")
        XCTAssertEqual(editedDraft.nameMessage, "Another window saved the name “\(newName)”. Click Done again to use your edit.")
        XCTAssertEqual(editedDraft.name, other.name)
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: fixture.root, id: original.slug), expected)
        XCTAssertTrue(editedDraft.finish(), "The user can explicitly use the same name as another VM")
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: fixture.root, id: original.slug).name, other.name)
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: fixture.root, id: other.slug), other)
    }

    func testExternalSpellingChangeBlocksStalePortSave() throws {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        var saved = f.config("work")
        saved.name = "한글"
        saved.displayName = saved.name
        f.save(saved)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let draft = HvfVMSettingsDraft(session: session)
        saved.name = saved.name.decomposedStringWithCanonicalMapping
        saved.displayName = saved.name
        XCTAssertTrue(VMLibrary.save(saved, rootURL: f.root))
        draft.forwards = "8080:80"
        XCTAssertFalse(draft.finish())
        XCTAssertTrue(draft.forwardsMessage?.contains("Refresh Library") == true)
        let reopened = try NativeLibraryReader.readConfig(rootURL: f.root, id: saved.slug)
        XCTAssertTrue(reopened.name.utf8.elementsEqual(saved.name.utf8))
        XCTAssertTrue(reopened.displayName.utf8.elementsEqual(saved.displayName.utf8))
        XCTAssertNil(reopened.portForwards)

        library.reload()
        let refreshed = try XCTUnwrap(library.hvfRuntimeDetailSession(for: XCTUnwrap(library.vms.first)))
        let retry = HvfVMSettingsDraft(session: refreshed)
        retry.forwards = "8080:80"
        XCTAssertTrue(retry.finish(), retry.forwardsMessage ?? "")
        let updated = try NativeLibraryReader.readConfig(rootURL: f.root, id: saved.slug)
        XCTAssertTrue(updated.name.utf8.elementsEqual(saved.name.utf8))
        XCTAssertEqual(updated.portForwards, "8080:80")
    }

    func testUntouchedSettingsTracksSpellingSavedByAnotherWindowBeforeEditing() async throws {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        var saved = f.config("work")
        saved.name = "한글"
        saved.displayName = saved.name
        f.save(saved)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let host = NSHostingView(rootView: HvfVMSettingsSheet(session: session))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 680),
                              styleMask: [], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        typealias UI = FirstRunOptionalRecoveryFixture
        await UI.settle(host)
        let other = HvfVMSettingsDraft(session: session)
        other.name = saved.name.decomposedStringWithCanonicalMapping
        XCTAssertTrue(other.finish())
        await UI.settle(host)
        let field = try XCTUnwrap(UI.fields(host).first { $0.stringValue == saved.name })
        UI.edit(field, to: "Work")
        await UI.settle(host)
        XCTAssertTrue(HvfVMSettingsDraft.saveOpenSheets(), "The other save preceded this edit, so there is no conflict")
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: f.root, id: saved.slug).name, "Work")
    }

    func testKoreanNameSpellingSurvivesAnotherSettingsSaveAfterMove() throws {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        var original = f.config("work")
        let composed = "한글 서울", decomposed = composed.decomposedStringWithCanonicalMapping
        original.name = composed
        original.displayName = composed
        f.save(original)
        let folder = f.root.appendingPathComponent("moved")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let moved = try XCTUnwrap(VMLibrary.moveWindowsHVFBundle(original, to: folder, rootURL: f.root))
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: moved))
        let edit = HvfVMSettingsDraft(session: session), other = HvfVMSettingsDraft(session: session)
        let stale = HvfVMSettingsDraft(session: session)
        stale.name = "Other"
        edit.name = decomposed
        XCTAssertTrue(edit.finish())
        other.forwards = "8080:80"
        XCTAssertTrue(other.finish())
        let reopened = try NativeLibraryReader.readConfig(rootURL: f.root, id: original.slug)
        XCTAssertEqual(reopened.portForwards, "8080:80")
        XCTAssertTrue(reopened.name.utf8.elementsEqual(decomposed.utf8))
        XCTAssertTrue(reopened.displayName.utf8.elementsEqual(decomposed.utf8))
        XCTAssertTrue(other.name.utf8.elementsEqual(decomposed.utf8))
        XCTAssertFalse(stale.finish(), "An edited draft must still confirm the other window’s save")
        edit.name = composed
        XCTAssertTrue(edit.finish())
        let final = try NativeLibraryReader.readConfig(rootURL: f.root, id: original.slug)
        XCTAssertTrue(final.name.utf8.elementsEqual(composed.utf8))
        XCTAssertEqual(final.bundlePath, moved.bundlePath)
    }

    func testImplicitSavesCannotConfirmAConflictingRename() throws {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        let saved = f.config(); f.save(saved)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let draft = HvfVMSettingsDraft(session: session), other = HvfVMSettingsDraft(session: session)
        draft.didAppear()
        draft.name = "Lab"
        other.name = "Work"
        XCTAssertTrue(other.finish())
        XCTAssertFalse(draft.finish(), "Warn before replacing the other window’s edit")
        XCTAssertFalse(HvfVMSettingsDraft.saveOpenSheets(), "Quit is not a second Done")
        XCTAssertEqual(draft.name, "Lab")
        draft.forwards = "8080:80"
        draft.didDisappear()
        let reopened = try NativeLibraryReader.readConfig(rootURL: f.root, id: saved.slug)
        XCTAssertEqual(reopened.name, "Work")
        XCTAssertEqual(library.latestConfiguration(for: saved).name, "Work")
        XCTAssertEqual(reopened.portForwards, "8080:80", "Unrelated changes still save")
        XCTAssertTrue(library.operationError?.contains("Work") == true)
        XCTAssertFalse(library.operationError?.contains("Done") == true, "The sheet is gone")
    }

    func testInvalidAndBusyRenameKeepTheSavedName() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        let original = fixture.config()
        fixture.save(original)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: original))
        let draft = HvfVMSettingsDraft(session: session)
        draft.name = " "
        XCTAssertFalse(draft.finish())
        XCTAssertEqual(draft.nameMessage, "Enter a VM name with 1 to 128 characters and no control characters.")
        session.connectionState = .booting
        defer { session.connectionState = .stopped }
        draft.name = "새 이름"
        XCTAssertFalse(draft.finish())
        XCTAssertNotNil(draft.nameMessage)
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: fixture.root, id: original.slug), original)
    }

    func testDoneSavesTypedPathsAndClearedForwardsWithoutReturn() throws {
        let f = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { f.clean() }
        var saved = f.config(); saved.portForwards = "8080:80"; f.save(saved)
        let library = f.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let draft = HvfVMSettingsDraft(session: session)
        draft.shareEnabled = true; draft.host = f.root.path; draft.guest = "C:\\shared"; draft.forwards = ""
        XCTAssertTrue(draft.finish())
        let file = try JSONDecoder().decode(VMConfig.self, from: Data(contentsOf: f.registration(saved)))
        XCTAssertEqual(file.sharedFolderHostPath, f.root.path)
        XCTAssertEqual(file.sharedFolderGuestPath, "C:\\shared")
        XCTAssertNil(file.portForwards)
    }

    func testSecondSettingsSheetUsesLatestMacFolderWhenEditingWindowsDestination() throws {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        var saved = f.config()
        saved.sharedFolderHostPath = f.root.appendingPathComponent("First").path
        saved.sharedFolderGuestPath = "C:\\shared"
        f.save(saved)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let first = HvfVMSettingsDraft(session: session)
        let second = HvfVMSettingsDraft(session: session)
        let editing = HvfVMSettingsDraft(session: session)
        editing.guest = "C:\\unfinished"

        let newHost = f.root.appendingPathComponent("Second").path
        first.host = newHost
        XCTAssertTrue(first.finish())
        XCTAssertTrue(second.commitShare(), "Focusing and leaving the unedited field must not save")
        XCTAssertEqual(second.host, newHost)
        editing.refreshShare()
        XCTAssertEqual(editing.guest, "C:\\unfinished", "Don’t erase a draft while the user is still editing")
        XCTAssertFalse(editing.commitShare(), "An edit started before the other save must not restore the old folder")
        XCTAssertNotNil(editing.shareMessage)
        XCTAssertEqual(editing.host, newHost)
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: f.root, id: saved.slug).sharedFolderGuestPath, "C:\\shared")

        second.guest = "C:\\work"
        XCTAssertTrue(second.finish())
        let file = try NativeLibraryReader.readConfig(rootURL: f.root, id: saved.slug)
        XCTAssertEqual(file.sharedFolderHostPath, newHost)
        XCTAssertEqual(file.sharedFolderGuestPath, "C:\\work")
    }

    /// Done while Windows restarts (Guest Tools not back yet) is refused while Windows runs, rightly, but the
    /// refusal dropped the forwards already changed live this run: vm.json kept the old rules at the stop.
    func testDoneDuringAWindowsRestartKeepsTheLiveForwardsForTheStop() throws {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        var saved = f.config(); saved.portForwards = "8080:80"; f.save(saved)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        session.connectionState = .connected(host: "guest")
        session.handle(.serviceStart(tMs: 1))
        let sheet = HvfVMSettingsDraft(session: session)
        sheet.forwards = "3390:3389"
        XCTAssertTrue(sheet.commitForwards(), "live; vm.json follows at the stop")
        sheet.forwards = "3390:3389, 5900:5900" // typed, not yet committed
        session.handle(.unknown(HvfGuestResetRecord.processRecreation))
        XCTAssertFalse(sheet.finish(), "refused while Windows runs")
        XCTAssertEqual(HvfPortForwards.text(session.config.portForwards), "3390:3389")
        session.connectionState = .stopped
        session.markStopped()
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: f.root, id: saved.slug).portForwards, "3390:3389")
    }

    func testOlderSettingsSheetCannotRestoreRemovedPortForwards() throws {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        var saved = f.config()
        saved.portForwards = "8080:80, 3390:3389"
        f.save(saved)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        // The Library and Windows display can both open Settings while Guest Tools is connected.
        // Simulate only the service event; live changes append to the fixture’s control file.
        session.connectionState = .connected(host: "guest")
        session.handle(.serviceStart(tMs: 1))
        let librarySheet = HvfVMSettingsDraft(session: session)
        let displaySheet = HvfVMSettingsDraft(session: session)
        displaySheet.forwards = "8080:80, 3391:3389"

        librarySheet.forwards = "3390:3389"
        XCTAssertTrue(librarySheet.finish())
        XCTAssertFalse(displaySheet.finish(), "Done must not restore a rule another sheet removed")
        XCTAssertEqual(HvfPortForwards.text(session.config.portForwards), "3390:3389")
        XCTAssertNotNil(displaySheet.forwardsMessage)
        XCTAssertEqual(displaySheet.forwards, "3390:3389")

        displaySheet.forwards = "3391:3389"
        XCTAssertTrue(displaySheet.finish())
        let control = URL(fileURLWithPath: session.config.ctlFilePath)
        let lines = try String(contentsOf: control, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.filter { $0.hasPrefix("BVNETFORWARD") }, ["BVNETFORWARD 3390:3389", "BVNETFORWARD 3391:3389"])
        session.connectionState = .stopped
        session.markStopped()
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: f.root, id: saved.slug).portForwards, "3391:3389")
    }

    func testInvalidPortForwardKeepsSettingsOpenOnlyWhileNetworkingIsOn() throws {
        let f = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { f.clean() }
        var saved = f.config(); saved.portForwards = "8080:80"; f.save(saved)
        let library = f.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let draft = HvfVMSettingsDraft(session: session)
        draft.forwards = "not-a-port"
        XCTAssertFalse(draft.finish())
        XCTAssertEqual(draft.forwards, "not-a-port")
        XCTAssertNotNil(draft.forwardsMessage)
        XCTAssertNil(session.applyNetworkToggle(false).message)
        XCTAssertTrue(draft.finish(), "Offline settings can close with the port field hidden")
        let file = try JSONDecoder().decode(VMConfig.self, from: Data(contentsOf: f.registration(saved)))
        XCTAssertEqual(file.networkEnabled, false)
        XCTAssertEqual(file.portForwards, "8080:80")
        let reopened = HvfVMSettingsDraft(session: session)
        XCTAssertEqual(reopened.forwards, "8080:80")
    }

    func testStartWaitsForTheLastSettingsSheetToClose() throws {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        let saved = f.config()
        f.save(saved)
        let library = f.library()
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let dashboard = HvfVMSettingsDraft(session: session)
        let display = HvfVMSettingsDraft(session: session)
        dashboard.didAppear()
        display.didAppear()
        dashboard.didDisappear()
        guard case let .refused(message) = session.requestGUIStart(configuration: session.config) else {
            return XCTFail("Start must not admit a visible settings draft")
        }
        XCTAssertEqual(message, "Close Settings before starting Windows.")
        display.didDisappear()
        XCTAssertTrue(session.openSettingsSheets.isEmpty)
    }

    /// The sheet also closes without Done, for example when a finished Duplicate selects the copy.
    /// Before: the typed name was dropped, and nothing told the user.
    func testClosingWithoutDoneSavesTheTypedNameAndReportsWhatWasNotSaved() throws {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        let saved = f.config(); f.save(saved)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let renamed = HvfVMSettingsDraft(session: session)
        renamed.didAppear()
        renamed.name = "Work PC"
        renamed.didDisappear()
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: f.root, id: saved.slug).name, "Work PC")
        XCTAssertNil(library.operationError)

        let invalid = HvfVMSettingsDraft(session: session)
        invalid.name = " "
        invalid.didDisappear()
        XCTAssertEqual(library.operationError, "Enter a VM name with 1 to 128 characters and no control characters.")
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: f.root, id: saved.slug).name, "Work PC")
    }

    /// ⌘Q with Settings open: the typed name and port forwards were dropped (they save on Return, Done,
    /// or a focus change, and the sheet's onDisappear doesn't run at quit).
    func testQuitSavesWhatOpenSettingsSheetsHold() throws {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        let saved = f.config(); f.save(saved)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let sheet = HvfVMSettingsDraft(session: session)
        sheet.didAppear()
        sheet.name = "Work PC"
        sheet.forwards = "8080:80"
        HvfVMSettingsDraft.saveOpenSheets()
        let file = try NativeLibraryReader.readConfig(rootURL: f.root, id: saved.slug)
        XCTAssertEqual(file.name, "Work PC")
        XCTAssertEqual(file.portForwards, "8080:80")
        sheet.didDisappear()
    }

    func testQuitLeavesAnUnsavedSettingsEditOpen() throws {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        let saved = f.config(); f.save(saved)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let draft = HvfVMSettingsDraft(session: session)
        draft.didAppear()
        defer { draft.didDisappear() }
        let wasQuitting = ControlDisplayClose.quitting
        defer { ControlDisplayClose.quitting = wasQuitting }
        let delegate = ControlAppDelegate()

        draft.name = " "
        XCTAssertEqual(delegate.shouldTerminate(reason: .user), .terminateCancel)
        XCTAssertFalse(ControlDisplayClose.quitting)
        XCTAssertTrue(session.openSettingsSheets.contains(ObjectIdentifier(draft)))
        XCTAssertNotNil(draft.nameMessage)
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: f.root, id: saved.slug).name, saved.name)

        draft.name = "Work PC"
        XCTAssertEqual(delegate.shouldTerminate(reason: .user), .terminateNow)
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: f.root, id: saved.slug).name, "Work PC")

        draft.name = " "
        XCTAssertEqual(delegate.shouldTerminate(reason: .logoutRestartOrShutdown), .terminateNow)
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: f.root, id: saved.slug).name, "Work PC")
    }

    /// Records being brought forward instead of appearing on screen.
    private final class UnshownWindow: NSWindow {
        var parentForSheet: NSWindow?
        var raised = 0
        override var sheetParent: NSWindow? { parentForSheet }
        override func makeKeyAndOrderFront(_ sender: Any?) { raised += 1 }
    }

    /// Before: AppKit's default blocked Quit while the Settings sheet was open, and a quit cancelled by an
    /// edit that can't be saved showed nothing.
    func testQuitReachesOpenSettingsAndShowsTheEditItCouldNotSave() async throws {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        let saved = f.config(); f.save(saved)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        func unshown() -> UnshownWindow {
            let window = UnshownWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 400),
                                       styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            return window
        }
        let window = unshown(), parent = unshown()
        XCTAssertTrue(window.preventsApplicationTerminationWhenModal, "AppKit's default")
        var sheet = HvfVMSettingsSheet(session: session)
        sheet.captureHeight = 400
        let host = NSHostingView(rootView: sheet)
        window.contentView = host
        defer { window.contentView = nil }
        typealias UI = FirstRunOptionalRecoveryFixture
        await UI.settle(host)
        let deadline = ContinuousClock.now + .seconds(2)
        while !(window.delegate is HvfSettingsDismissGuard.Coordinator), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let coordinator = try XCTUnwrap(window.delegate as? HvfSettingsDismissGuard.Coordinator)
        var activated = 0
        coordinator.activateApp = { activated += 1 }
        XCTAssertFalse(window.preventsApplicationTerminationWhenModal, "Quit must reach the app delegate")

        func forwards() -> NSTextField? {
            UI.fields(host).first { $0.placeholderString == "8080:80, 3390:3389" }
        }
        let field = try XCTUnwrap(forwards())
        XCTAssertTrue(field.visibleRect.isEmpty, "Network starts below the visible part")
        UI.edit(field, to: "not-a-port")
        await UI.settle(host)
        let wasQuitting = ControlDisplayClose.quitting
        defer { ControlDisplayClose.quitting = wasQuitting }
        let delegate = ControlAppDelegate()
        XCTAssertEqual(delegate.shouldTerminate(reason: .logoutRestartOrShutdown), .terminateNow)
        XCTAssertEqual([window.raised, activated], [0, 0], "A logout goes on, so nothing comes forward")
        XCTAssertTrue(forwards()?.visibleRect.isEmpty == true)

        XCTAssertEqual(delegate.shouldTerminate(reason: .user), .terminateCancel)
        XCTAssertEqual([window.raised, activated], [1, 1])
        let scrolled = ContinuousClock.now + .seconds(2)
        while forwards()?.visibleRect.isEmpty != false, ContinuousClock.now < scrolled {
            try await Task.sleep(for: .milliseconds(10))
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertTrue(forwards()?.visibleRect.isEmpty == false, "The bad field is on screen")

        window.parentForSheet = parent
        XCTAssertEqual(delegate.shouldTerminate(reason: .user), .terminateCancel)
        XCTAssertEqual([parent.raised, window.raised], [1, 1], "A sheet comes forward with its parent window")

        UI.edit(try XCTUnwrap(forwards()), to: "8080:80")
        await UI.settle(host)
        XCTAssertEqual(delegate.shouldTerminate(reason: .user), .terminateNow)
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: f.root, id: saved.slug).portForwards, "8080:80")
        XCTAssertEqual([parent.raised, window.raised], [1, 1])
    }

    /// Turning sharing on only reveals the fields. Before: it saved at once with an empty Mac folder,
    /// which showed a warning before the user could type anything.
    func testTurningSharingOnWithoutAFolderWaitsForDone() throws {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        let saved = f.config(); f.save(saved)
        let original = try Data(contentsOf: f.registration(saved))
        let library = f.library()
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let draft = HvfVMSettingsDraft(session: session)
        let settings = HvfSharedFolderSettings(session: session,
            enabled: Binding(get: { draft.shareEnabled }, set: { draft.shareEnabled = $0 }),
            hostDir: Binding(get: { draft.host }, set: { draft.host = $0 }),
            guestDir: Binding(get: { draft.guest }, set: { draft.guest = $0 }),
            toWindowsOnly: Binding(get: { draft.toWindowsOnly }, set: { draft.toWindowsOnly = $0 }),
            commit: { draft.commitShare() })
        settings.setEnabled(true)
        XCTAssertTrue(draft.shareEnabled)
        XCTAssertNil(draft.shareMessage)
        XCTAssertEqual(try Data(contentsOf: f.registration(saved)), original)
        XCTAssertFalse(draft.finish(), "Done still asks for the Mac folder")
        XCTAssertEqual(draft.shareMessage, "Enter the full path to a Mac folder and a destination path in Windows.")
    }

    func testExperimentalTextCommitsReachLaunchConfiguration() throws {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        let library = f.library()
        let session = library.experimentalHvfRuntimeSession()
        let draft = HvfVMSettingsDraft(session: session)
        draft.shareEnabled = true; draft.host = f.root.path; draft.guest = "C:\\shared"
        draft.forwards = "8080:80"
        XCTAssertTrue(draft.commitShare())
        XCTAssertTrue(draft.commitForwards())
        XCTAssertEqual(session.config.shareHostDir, f.root.path)
        XCTAssertEqual(session.config.shareGuestDir, "C:\\shared")
        XCTAssertEqual(session.config.portForwards, [HvfPortForward(host: 8080, guest: 80)])
    }
}
