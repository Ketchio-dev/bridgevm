import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfSharedFolderPreferenceSaveTests: XCTestCase {
    private static let shareKeys = ["sharedFolderHostPath", "sharedFolderGuestPath"]

    private func chosenFolder(_ fixture: HvfRuntimeSessionStoreFixture) throws -> HvfSharedFolderSelection {
        let folder = fixture.root.appendingPathComponent("chosen-share", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return HvfSharedFolderSelection(hostPath: folder.path, guestPath: "C:\\bridgevm-share")
    }

    private func lines(_ data: Data) -> [Substring] {
        String(decoding: data, as: UTF8.self).split(separator: "\n").filter { line in
            !Self.shareKeys.contains { line.contains("\"\($0)\" :") }
        }
    }

    func testDirectionOnlyEditSurvivesRelaunchWithoutGivingOlderAppsAWritablePath() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        var saved = fixture.config()
        saved.enableNewWindowsShare(otherRegistrations: [], home: fixture.root)
        let host = try XCTUnwrap(saved.sharedFolderHostPath)
        fixture.save(saved)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let draft = HvfVMSettingsDraft(session: session)
        draft.toWindowsOnly = true
        XCTAssertTrue(draft.commitShare())
        XCTAssertTrue(session.config.shareToWindowsOnly)

        let copy = try NativeLibraryReader.readConfig(rootURL: fixture.root, id: saved.slug)
        XCTAssertNil(copy.sharedFolderHostPath)
        XCTAssertNil(copy.sharedFolderGuestPath)
        XCTAssertEqual(copy.sharedFolder?.hostPath, host)
        XCTAssertEqual(copy.createSharedFolderOnStart, true)
        let launch = try XCTUnwrap(HvfEngineConfig.libraryVM(copy, rootURL: fixture.root))
        let args = launch.runnerArguments(manifestPath: "spec", runnerPath: "run", firmwareCodePath: "fw", probePath: "probe")
        XCTAssertFalse(args.contains("--agent-share-host"))
        let index = try XCTUnwrap(args.firstIndex(of: "--agent-share-to-windows"))
        XCTAssertEqual(args[index + 1], host)
        XCTAssertTrue(args.contains("C:\\bridgevm-share"))
        var another = saved
        another.enableNewWindowsShare(otherRegistrations: [copy], home: fixture.root)
        XCTAssertNotEqual(another.shareHostPath, host)
        XCTAssertNil(copy.windowsCloneRegistration(slug: "new", name: "New", bundle: fixture.root).sharedFolder)

        let reopened = HvfVMSettingsDraft(session: session)
        XCTAssertTrue(reopened.toWindowsOnly)
        reopened.toWindowsOnly = false
        XCTAssertTrue(reopened.commitShare())
        XCTAssertFalse(session.config.shareToWindowsOnly)
        let restored = try NativeLibraryReader.readConfig(rootURL: fixture.root, id: saved.slug)
        XCTAssertNil(restored.windowsCopyFolder)
        XCTAssertEqual(restored.sharedFolder, saved.sharedFolder)
    }

    func testAdditionalMacFoldersKeepSeparateStableDestinationsAndStopWithSharing() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        var saved = fixture.config()
        saved.enableNewWindowsShare(otherRegistrations: [], home: fixture.root)
        let main = try XCTUnwrap(saved.sharedFolder)
        fixture.save(saved)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let first = fixture.root.appendingPathComponent("one/자료::A")
        let second = fixture.root.appendingPathComponent("two/자료--a")
        for folder in [first, second] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            XCTAssertNil(session.addWindowsFolder(folder))
        }
        XCTAssertNotNil(session.addWindowsFolder(first.deletingLastPathComponent()))
        XCTAssertNotNil(session.addWindowsFolder(URL(fileURLWithPath: main.hostPath + "/nested")))
        let alias = fixture.root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: first)
        XCTAssertNotNil(session.addWindowsFolder(alias))
        XCTAssertNotNil(session.saveSharedFolderPreference(.init(hostPath: second.path, guestPath: main.guestPath)))
        XCTAssertNotNil(session.saveSharedFolderPreference(.init(hostPath: main.hostPath, guestPath: "c:/BRIDGEVM copies")))
        let copy = try NativeLibraryReader.readConfig(rootURL: fixture.root, id: saved.slug)
        let folders = try XCTUnwrap(copy.additionalWindowsFolders)
        XCTAssertEqual(folders.map(\.name), ["자료--A", "자료--a (2)"])
        XCTAssertEqual(copy.sharedFolder, main)
        XCTAssertNil(copy.windowsCloneRegistration(slug: "new", name: "New", bundle: fixture.root).additionalWindowsFolders)
        let launch = try XCTUnwrap(HvfEngineConfig.libraryVM(copy, rootURL: fixture.root))
        let args = launch.runnerArguments(manifestPath: "spec", runnerPath: "run", firmwareCodePath: "fw", probePath: "probe")
        XCTAssertTrue(args.contains("--agent-share-host"))
        let indices = args.indices.filter { args[$0] == "--agent-copy-folder" }
        XCTAssertEqual(indices.map { args[$0 + 1] }, [first.path, second.path])
        XCTAssertEqual(indices.map { args[$0 + 2] }, ["C:\\BridgeVM Copies\\자료--A", "C:\\BridgeVM Copies\\자료--a (2)"])
        let folder = try XCTUnwrap(folders.first)
        XCTAssertNil(session.removeWindowsFolder(folder))
        XCTAssertEqual(session.config.additionalWindowsFolders.map(\.name), ["자료--a (2)"])
        XCTAssertNil(session.saveSharedFolderPreference(nil))
        XCTAssertNil(try NativeLibraryReader.readConfig(rootURL: fixture.root, id: saved.slug).additionalWindowsFolders)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
    }

    func testSavingAddsOnlyShareKeysAndStoppingRestoresOriginalBytesAndDigest() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        var saved = fixture.config(); saved.networkEnabled = true; fixture.save(saved)
        let selection = try chosenFolder(fixture)
        let url = fixture.registration(saved), original = try Data(contentsOf: url)
        let library = fixture.library(probe: probe)
        let canonical = library.latestConfiguration(for: saved)
        let digest = try NativeRuntimeConfigurationIdentity.digest(config: canonical)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))

        XCTAssertNil(session.saveSharedFolderPreference(selection))
        let shared = try Data(contentsOf: url)
        XCTAssertEqual(lines(shared), lines(original), "Every other vm.json line is byte-for-byte unchanged")
        XCTAssertEqual(try JSONDecoder().decode(VMConfig.self, from: shared).sharedFolder, selection)

        let stopped = session.applySharedFolderSelection(nil)
        XCTAssertNil(stopped.selection); XCTAssertNil(stopped.message)
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(library.latestConfiguration(for: saved), canonical)
        XCTAssertEqual(try NativeRuntimeConfigurationIdentity.digest(config: library.latestConfiguration(for: saved)), digest)
        XCTAssertTrue(library.hvfRuntimeDetailSession(for: saved) === session)
        XCTAssertNil(session.config.shareHostDir); XCTAssertNil(session.config.shareGuestDir)
        XCTAssertEqual(probe.sessions, 1)
    }

    /// Launch shares a Mac folder that is missing for now (HvfEngineConfig.readiness), so Settings saves
    /// it too. Before: changing only the Windows folder of an imported VM before its first start was
    /// refused, and a successful save dropped the default folder's create-on-start flag.
    func testMissingMacFolderIsSavedAndAnUnchangedDefaultIsStillCreatedAtStart() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        var saved = fixture.config()
        saved.enableNewWindowsShare(otherRegistrations: [], home: fixture.root)
        fixture.save(saved)
        let host = try XCTUnwrap(saved.sharedFolderHostPath)
        XCTAssertFalse(FileManager.default.fileExists(atPath: host), "Created only at the first start")
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let draft = HvfVMSettingsDraft(session: session)
        draft.guest = "D:\\Mac"
        XCTAssertTrue(draft.finish(), draft.shareMessage ?? "")
        var file = try NativeLibraryReader.readConfig(rootURL: fixture.root, id: saved.slug)
        XCTAssertEqual(file.sharedFolder, HvfSharedFolderSelection(hostPath: host, guestPath: "D:\\Mac"))
        XCTAssertEqual(file.createSharedFolderOnStart, true)

        let unplugged = HvfSharedFolderSelection(hostPath: "/Volumes/Unplugged-\(UUID().uuidString)/Share", guestPath: "D:\\Mac")
        XCTAssertNil(session.saveSharedFolderPreference(unplugged))
        file = try NativeLibraryReader.readConfig(rootURL: fixture.root, id: saved.slug)
        XCTAssertEqual(file.sharedFolder, unplugged)
        XCTAssertNil(file.createSharedFolderOnStart, "A folder the user chose is never created by BridgeVM")
    }

    /// Sharing turned off and on again before a new VM's first start saves the same default folder, which
    /// BridgeVM still creates at start. Before: the off step dropped the create-on-start flag, so Windows
    /// started with a folder that never appeared and a notice to "reconnect" it.
    func testTurningSharingOffAndOnKeepsTheNewDefaultFolderCreatedAtStart() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        var saved = fixture.config()
        saved.enableNewWindowsShare(otherRegistrations: [], home: fixture.root)
        fixture.save(saved)
        let selection = try XCTUnwrap(saved.sharedFolder)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        XCTAssertNil(session.saveSharedFolderPreference(nil))
        XCTAssertNil(session.saveSharedFolderPreference(selection, home: fixture.root))
        let file = try NativeLibraryReader.readConfig(rootURL: fixture.root, id: saved.slug)
        XCTAssertEqual(file.sharedFolder, selection)
        XCTAssertEqual(file.createSharedFolderOnStart, true)
        let launch = try XCTUnwrap(HvfEngineConfig.libraryVM(file, rootURL: fixture.root))
            .preparingSharedFolder { XCTFail($0) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: selection.hostPath))
        XCTAssertNil(launch.missingShareFolder())
    }

    /// A relative path, a file or an empty Windows path is refused; nothing else is substituted.
    func testRelativeFileOrIncompleteSelectionIsNotSaved() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let folder = try chosenFolder(fixture)
        let file = fixture.root.appendingPathComponent("plain-file")
        try Data("not a folder".utf8).write(to: file)
        let url = fixture.registration(saved), original = try Data(contentsOf: url)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        for rejected in [
            HvfSharedFolderSelection(hostPath: "chosen-share", guestPath: folder.guestPath),
            HvfSharedFolderSelection(hostPath: file.path, guestPath: folder.guestPath),
            HvfSharedFolderSelection(hostPath: folder.hostPath, guestPath: "  "),
        ] {
            let result = session.applySharedFolderSelection(rejected)
            XCTAssertNotNil(result.message, rejected.hostPath)
            XCTAssertNil(result.selection, "vm.json still shares nothing")
            XCTAssertEqual(try Data(contentsOf: url), original)
        }
        XCTAssertTrue(probe.lookups.isEmpty, "Refused before any save check")
        XCTAssertNil(session.config.shareHostDir)
    }

    /// Runtime-view Start saves a typed but unsaved pair first, so every later start matches it.
    func testRuntimeViewStartSavesVisibleShareBeforeLaunching() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let selection = try chosenFolder(fixture)
        let url = fixture.registration(saved), original = try Data(contentsOf: url)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        XCTAssertNil(session.saveSharedFolderBeforeStart(nil), "Nothing visible, nothing saved")
        XCTAssertEqual(try Data(contentsOf: url), original)
        let relative = HvfSharedFolderSelection(hostPath: "chosen-share", guestPath: selection.guestPath)
        XCTAssertNotNil(session.saveSharedFolderBeforeStart(relative), "An unsavable share refuses the start")
        XCTAssertEqual(try Data(contentsOf: url), original)

        XCTAssertNil(session.saveSharedFolderBeforeStart(selection))
        XCTAssertEqual(library.latestConfiguration(for: saved).sharedFolder, selection)
        XCTAssertEqual(session.config.shareHostDir, selection.hostPath)
        let shared = try Data(contentsOf: url)
        XCTAssertNil(session.saveSharedFolderBeforeStart(selection))
        XCTAssertEqual(try Data(contentsOf: url), shared, "An already saved share is not rewritten")
        XCTAssertEqual(probe.lookups.count, 1)
        XCTAssertNil(library.experimentalHvfRuntimeSession().saveSharedFolderBeforeStart(relative),
                     "The experimental entry keeps view-local options")
    }

    func testSettingsAreDisabledAndSaveRefusedWhileRunningOrBusy() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let selection = try chosenFolder(fixture)
        let url = fixture.registration(saved), original = try Data(contentsOf: url)
        let library = fixture.library()
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let settings = HvfSharedFolderSettings(session: session, enabled: .constant(true),
            hostDir: .constant(selection.hostPath), guestDir: .constant(""), toWindowsOnly: .constant(false))
        XCTAssertFalse(settings.isDisabled)
        XCTAssertNil(settings.draft, "An empty guest path is still a draft")
        session.connectionState = .connected(host: "fixture")
        XCTAssertTrue(settings.isDisabled)
        XCTAssertNotNil(session.saveSharedFolderPreference(selection))
        XCTAssertNotNil(session.saveSharedFolderBeforeStart(selection))
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertNil(library.latestConfiguration(for: saved).sharedFolder)
        session.connectionState = .stopped
    }

    /// Saving one preference rebinds in place: other unsaved session options and earlier saves survive.
    func testSequentialSavesKeepSessionAndUnsavedOptions() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let selection = try chosenFolder(fixture)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        var edited = session.config; edited.ramMiB = 8192
        XCTAssertTrue(session.acceptStartConfiguration(edited))
        XCTAssertNil(session.saveSharedFolderPreference(selection))
        XCTAssertNil(session.applyNetworkToggle(false).message)
        XCTAssertNil(session.applyClipboardSyncToggle(false).message)
        let latest = library.latestConfiguration(for: saved)
        XCTAssertEqual(latest.sharedFolder, selection)
        XCTAssertEqual(latest.networkEnabled, false)
        XCTAssertEqual(latest.clipboardSyncEnabled, false)
        XCTAssertTrue(library.hvfRuntimeDetailSession(for: saved) === session)
        XCTAssertTrue(library.hvfRuntimeSessions.owns(session, for: latest))
        XCTAssertEqual(session.config.libraryContext?.config, latest)
        XCTAssertEqual(session.config.shareHostDir, selection.hostPath)
        XCTAssertFalse(session.config.virtioNet); XCTAssertFalse(session.config.clipboardSync)
        XCTAssertEqual(session.config.ramMiB, 8192, "An unsaved option is not reverted")
        XCTAssertNil(library.operationError)
        XCTAssertEqual(probe.sessions, 1)
    }

    /// A clone is a new VM: it keeps network/clipboard choices but never inherits the source's share.
    func testCloneRegistrationDropsSharedFolder() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        var template = fixture.config()
        template.networkEnabled = false; template.clipboardSyncEnabled = false
        template.sharedFolderHostPath = "/Users/source/share"; template.sharedFolderGuestPath = "C:\\bridgevm-share"
        let bundle = fixture.root.appendingPathComponent("copy/bundle.vmbridge", isDirectory: true)
        let copy = template.windowsCloneRegistration(slug: "copy", name: "Copy", bundle: bundle)
        XCTAssertNil(copy.sharedFolderHostPath); XCTAssertNil(copy.sharedFolderGuestPath)
        XCTAssertEqual(copy.networkEnabled, false); XCTAssertEqual(copy.clipboardSyncEnabled, false)
        XCTAssertEqual(copy.slug, "copy"); XCTAssertEqual(copy.bundlePath, bundle.path)
        XCTAssertEqual(copy.diskPath, bundle.appendingPathComponent("disks/hvf-target.raw").path)
        XCTAssertEqual(copy.installPending, false)
        XCTAssertNil(try XCTUnwrap(HvfEngineConfig.libraryVM(copy, rootURL: fixture.root)).shareHostDir)
    }
}
