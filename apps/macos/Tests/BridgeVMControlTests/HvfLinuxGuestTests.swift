import AppKit
import SwiftUI
import XCTest
@testable import BridgeVMControl

/// An imported Linux VM: what it is saved as, how it starts, and what a session without a guest agent does.
@MainActor
final class HvfLinuxGuestTests: XCTestCase {
    private typealias Owned = HvfOwnedRuntimeControllerTests.Fixture

    private func importLinux(_ disk: Data, named file: String) throws -> (root: URL, config: VMConfig) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("linux-import-" + UUID().uuidString)
        let library = root.appendingPathComponent("library", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let source = root.appendingPathComponent(file)
        try disk.write(to: source)
        let inputs = FirstRunImport.Inputs(displayName: "Fedora", diskPath: source.path, memMiB: 4096, cpuCount: 2, linux: true)
        let result = FirstRunImportWorker.run(inputs, libraryRoot: library, snapshotHelper: HvfMediaImportTestSupport.helper)
        guard case let .committed(config) = result else {
            XCTFail("\(result)")
            throw CocoaError(.fileReadUnknown)
        }
        return (root, config)
    }

    func testKVMIsOptInAndAnUnavailableHostStillAllowsLiveSaves() throws {
        let (root, saved) = try importLinux(HvfQCOW2TestImage.make().1, named: "linux.raw")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryModel(rootURL: root.appendingPathComponent("library"), migrateLegacy: false)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        func requestsKVM(_ config: HvfEngineConfig) -> Bool {
            config.runnerArguments(manifestPath: "m", runnerPath: "r", firmwareCodePath: "f",
                                   probePath: "p").contains("--helper-nested-virtualization")
        }
        XCTAssertFalse(requestsKVM(session.config))
        XCTAssertTrue(session.applyNestedVirtualizationToggle(true) == (true, nil))
        let enabled = library.latestConfiguration(for: saved)
        XCTAssertTrue(requestsKVM(try XCTUnwrap(HvfEngineConfig.libraryVM(enabled))))
        XCTAssertTrue(requestsKVM(session.config))
        var windows = session.config
        windows.linuxGuest = false
        XCTAssertFalse(requestsKVM(windows))
        session.suspendReported("BVSUSPEND resumed")
        XCTAssertFalse(session.usingNestedVirtualization)
        XCTAssertNil(session.liveSnapshotBlocker)
        session.handle(.unknown("BVNESTED enabled"))
        XCTAssertNil(session.nestedNotice)
        XCTAssertTrue(session.usingNestedVirtualization)
        XCTAssertTrue(session.liveSnapshotBlocker?.contains("nested virtualization") == true)
        if case let .refused(why) = session.requestSuspend() {
            XCTAssertTrue(why.contains("nested virtualization"))
        } else { XCTFail("EL2 registers cannot be saved yet") }
        session.handle(.unknown("BVNESTED unavailable"))
        XCTAssertNotNil(session.nestedNotice)
        XCTAssertFalse(session.usingNestedVirtualization)
        XCTAssertNil(session.liveSnapshotBlocker)
        XCTAssertTrue(session.applyNestedVirtualizationToggle(false) == (false, nil))
        XCTAssertNil(library.latestConfiguration(for: saved).nestedVirtualizationEnabled)
        XCTAssertEqual(HvfVMSettingsSheet.Destination.matches("KVM", linux: true), [.hardware])
        XCTAssertTrue(HvfVMSettingsSheet.Destination.matches("KVM").isEmpty)
    }

    func testALinuxVMSharesOnlyTheFolderTheUserChose() throws {
        let (root, saved) = try importLinux(HvfQCOW2TestImage.make().1, named: "linux.raw")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryModel(rootURL: root.appendingPathComponent("library"), migrateLegacy: false)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        XCTAssertNil(session.config.shareHostDir)
        let draft = HvfVMSettingsDraft(session: session)
        draft.shareEnabled = true
        draft.host = root.path
        XCTAssertTrue(draft.commitShare(), draft.shareMessage ?? "")
        XCTAssertEqual(session.config.shareHostDir, root.path)
        let args = session.config.runnerArguments(manifestPath: "m", runnerPath: "r", firmwareCodePath: "f", probePath: "p",
                                                  agentAssetsDir: "/assets")
        XCTAssertEqual(args.firstIndex(of: "--agent-share-host").map { args[$0 + 1] }, root.path)

        let sharing = HvfSharedFolderSettings(session: session, enabled: .constant(true),
                                             hostDir: .constant(root.path), guestDir: .constant(draft.guest),
                                             toWindowsOnly: .constant(false))
        XCTAssertTrue(sharing.caption.contains("read-only at /media/Mac"))
        XCTAssertFalse(sharing.caption.contains("Windows folder"))
        XCTAssertTrue(sharing.caption.contains("systemd 254 or later and virtiofs"))
        // A snapshot taken without sharing is restored: it continues only once sharing is off again.
        try Data().write(to: HvfSuspend.stateURL(bundlePath: saved.bundlePath))
        XCTAssertTrue(session.isSuspended)
        XCTAssertFalse(sharing.isDisabled)
        XCTAssertTrue(sharing.caption.contains("on or off"))
        XCTAssertTrue(sharing.caption.contains("recommend choosing the same folder"))
        XCTAssertNil(session.saveSharedFolderPreference(nil))
        XCTAssertNil(session.config.shareHostDir)
    }

    func testAnImportedLinuxDiskBecomesALibraryVMThatStartsWithoutTheWindowsParts() throws {
        let (image, raw) = HvfQCOW2TestImage.make()
        for (bytes, file) in [(raw, "linux.raw"), (image, "linux.qcow2")] {
            let (root, imported) = try importLinux(bytes, named: file)
            defer { try? FileManager.default.removeItem(at: root) }
            let library = root.appendingPathComponent("library")
            let saved = try XCTUnwrap(VMLibrary.list(rootURL: library).first)
            XCTAssertEqual(saved, imported)
            XCTAssertTrue(saved.isLinux)
            XCTAssertEqual(NativeLibraryRecord(config: saved, rootURL: library).guestOS, "linux")
            XCTAssertNil(saved.sharedFolderHostPath)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(saved.diskPath))).prefix(raw.count), raw)

            let vars = URL(fileURLWithPath: saved.bundlePath).appendingPathComponent("metadata/hvf-vars.fd")
            let store = try Data(contentsOf: vars, options: .alwaysMapped)
            XCTAssertEqual(store.count, 64 << 20)
            XCTAssertFalse(HvfWindowsBootSeed.varstoreContainsLiveVariable(store, name: "Boot0000"))
            XCTAssertNoThrow(try HvfWindowsBootSeed.seed(varStore: store, esp: .init(
                partitionGUID: Data(count: 16), firstLBA: 1, lastLBA: 2, partitionNumber: 1)), "a store the firmware can add to")

            let launch = try XCTUnwrap(HvfEngineConfig.libraryVM(saved, rootURL: library))
            let args = launch.runnerArguments(manifestPath: "m", runnerPath: "r", firmwareCodePath: "f", probePath: "p",
                                              agentAssetsDir: "/assets")
            for flag in ["--helper-linux-guest", "--helper-agent-control", "--helper-suspend-state", "--virtio-gpu", "--virtio-net", "--helper-hda",
                         "--agent-clipboard-sync"] {
                XCTAssertTrue(args.contains(flag), flag)
            }
            var older = saved
            older.clipboardSyncEnabled = nil
            XCTAssertEqual(HvfEngineConfig.libraryVM(older, rootURL: library)?.clipboardSync, false)
            for flag in ["--helper-agent-update", "--helper-vtpm-state",
                         "--agent-share-host", "--virtio-gpu-3d"] {
                XCTAssertFalse(args.contains(flag), flag)
            }
        }
    }

    /// Linux has no other display: a copy of BridgeVM without the 3D stack must not leave it without one.
    func testThreeDIsAChoiceForLinuxAndItsDisplayStaysWithoutTheStack() throws {
        let (root, imported) = try importLinux(HvfQCOW2TestImage.make().1, named: "linux.raw")
        defer { try? FileManager.default.removeItem(at: root) }
        var saved = imported
        saved.experimental3DAllowed = true
        let launch = try XCTUnwrap(HvfEngineConfig.libraryVM(saved, rootURL: root.appendingPathComponent("library")))
        func arguments(_ config: HvfEngineConfig) -> [String] {
            config.runnerArguments(manifestPath: "m", runnerPath: "r", firmwareCodePath: "f", probePath: "p")
        }
        XCTAssertTrue(arguments(launch).contains("--virtio-gpu-3d"))
        let resources = root.appendingPathComponent("BridgeVM.app/Contents/Resources")
        let without = arguments(launch.runnable3D(repoRoot: resources))
        XCTAssertFalse(without.contains("--virtio-gpu-3d"))
        XCTAssertTrue(without.contains("--virtio-gpu"))
    }

    func testInstallerThatDisappearsWhileChoosingLeavesThePreviousSelectionAlone() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        var saved = fixture.config("fedora")
        saved.bootMode = HvfLinuxGuest.bootMode
        saved.isoPath = fixture.root.appendingPathComponent("previous.iso").path
        fixture.save(saved)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let panel = SelectionPanelStub(), iso = fixture.root.appendingPathComponent("Fedora.iso")
        try (Data(count: 0x8001) + Data("CD001".utf8)).write(to: iso)
        panel.url = iso
        var message: String?
        FileSelection.present(panel, directories: false, extensions: ["iso"]) { message = session.applyInstallerISO($0.path) }
        try FileManager.default.removeItem(at: iso)
        panel.complete(.OK)
        XCTAssertEqual(message, "BridgeVM can’t read the Linux ISO. Reconnect its drive, or choose the ISO again.")
        XCTAssertEqual(session.config.installerISO, saved.isoPath)
        XCTAssertEqual(VMLibrary.list(rootURL: fixture.root).first?.isoPath, saved.isoPath)
    }

    /// The ISO is read in place, and stays attached until the user removes it.
    func testALinuxInstallerISOGetsAnEmptyDiskAndCanBeRemoved() throws {
        var iso = Data(count: 0x8001)
        iso.append(Data("CD001".utf8))
        let (root, config) = try importLinux(iso, named: "fedora.iso")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("library"), source = root.appendingPathComponent("fedora.iso")
        XCTAssertTrue(config.isLinux)
        XCTAssertEqual(config.isoPath, source.path)
        let disk = try URL(fileURLWithPath: XCTUnwrap(config.diskPath)).resourceValues(forKeys: [.fileSizeKey, .totalFileAllocatedSizeKey])
        XCTAssertEqual(disk.fileSize, 64 << 30)
        XCTAssertLessThan(try XCTUnwrap(disk.totalFileAllocatedSize), 1 << 20, "sparse")

        func arguments(_ config: VMConfig) throws -> [String] {
            try XCTUnwrap(HvfEngineConfig.libraryVM(config, rootURL: library))
                .runnerArguments(manifestPath: "m", runnerPath: "r", firmwareCodePath: "f", probePath: "p")
        }
        let args = try arguments(config)
        XCTAssertEqual(args.firstIndex(of: "--helper-installer-iso").map { args[$0 + 1] }, source.path)

        let model = LibraryModel(rootURL: library, migrateLegacy: false)
        let session = try XCTUnwrap(model.hvfRuntimeDetailSession(for: config))
        XCTAssertNotNil(session.applyInstallerISO(config.diskPath), "not an ISO")
        XCTAssertFalse(session.config.rollback)
        XCTAssertNil(session.applyRollbackToggle(true).message)
        let sheet = HvfVMSettingsSheet(session: session)
        XCTAssertTrue(sheet.rollbackToggle.caption?.contains("installation") == true)
        XCTAssertNil(session.applyInstallerISO(nil))
        XCTAssertFalse(sheet.rollbackToggle.caption?.contains("installation") == true)
        XCTAssertNil(session.config.installerISO)
        let saved = try XCTUnwrap(VMLibrary.list(rootURL: library).first)
        XCTAssertNil(saved.isoPath)
        XCTAssertFalse(try arguments(saved).contains("--helper-installer-iso"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    private func linuxSession(_ f: Owned) throws -> HvfEngineSession {
        var config = f.base.config
        config.linuxGuest = true
        let session = HvfEngineSession(config: config, repoRoot: f.base.root) { _ in false }
        f.bind(session)
        f.controller.receive(.ready)
        session.beginOwnedInputBoot()
        return session
    }

    func testARunningLinuxTakesKeysAndShutsDownThroughThePowerButton() throws {
        let f = try Owned(inputFile: true); defer { f.clean() }
        let session = try linuxSession(f)
        defer { session.closeLiveInput() }
        XCTAssertEqual(LibraryDashboardRuntimeState(session: session, observedRunning: true), .running)
        XCTAssertTrue(session.keyMapping.modifierChords, "no agent has to say it takes chords")
        XCTAssertTrue(session.sendKeyDown("ctrl+l", keyCode: 37, repeat: false))
        session.sendKeyUp(keyCode: 37)
        let view = FBLayerView(session: session)
        defer { view.teardown() }
        for (code, again) in [(UInt16(0x68), false), (0x68, true), (0x66, false)] { // 한/영 held, then 한자
            view.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, characters: "\u{10}", charactersIgnoringModifiers: "\u{10}", isARepeat: again, keyCode: code)))
        }

        let menu = HvfVirtualMachineMenuState(session: session)
        XCTAssertTrue(menu.sendsKeys && menu.pauses && menu.restarts && menu.stops && menu.linux)
        XCTAssertTrue(menu.takesDisc)
        session.ownedStartNow = { 1_000_000 }
        session.refreshAgentSilence()
        XCTAssertNil(session.agentSilenceNotice.shown)
        XCTAssertNil(session.copyDroppedFiles([URL(fileURLWithPath: "/etc/hosts")]), "no agent answers")
        XCTAssertEqual(session.fileDrops.notice?.text, HvfLinuxFileDrop.noAgent)

        XCTAssertEqual(session.stopOwned(expectedToken: f.controller.identity.token), .requested)
        let input = URL(fileURLWithPath: f.base.config.evidenceDir).appendingPathComponent("input.ctl")
        XCTAssertEqual(try String(contentsOf: input, encoding: .utf8), "KEY down:ctrl+l\nKEY up:ctrl+l\nKEY lang1\nKEY lang2\nPOWERBUTTON\n")
        XCTAssertEqual(session.stopWait?.message(linux: true),
            "BridgeVM first presses the power button in Linux. During startup this can take half a minute. "
            + "Answer any prompt in the VM window. A retry may ask the guest agent to shut down Linux directly.")
    }

    /// Copy Files to VM was greyed out without a reason when Linux had no qemu-guest-agent.
    func testCopyFilesSaysWhichPackageARunningLinuxNeeds() throws {
        let f = try Owned(inputFile: true); defer { f.clean() }
        let session = try linuxSession(f)
        defer { session.closeLiveInput() }
        var offered: Bool { HvfVirtualMachineMenuState(session: session).copiesFiles }
        XCTAssertTrue(offered)
        XCTAssertFalse(session.canCopyFilesFromMac)
        XCTAssertTrue(try XCTUnwrap(session.copyFilesRefusal).contains("install qemu-guest-agent"))
        session.handle(.unknown("BVSLEEP asleep"))
        XCTAssertFalse(offered)
        XCTAssertNil(session.copyFilesRefusal)
        session.handle(.unknown("BVSLEEP awake"))
        session.handle(.unknown("BVQGA ready"))
        XCTAssertTrue(offered && session.canCopyFilesFromMac)
        XCTAssertNil(session.copyFilesRefusal)
    }

    func testLinuxWarnsBeforeShutDownAgainCanUseTheAgent() throws {
        let f = try Owned(inputFile: true); defer { f.clean() }
        let session = try linuxSession(f)
        defer { session.closeLiveInput() }
        session.handle(.unknown("BVQGA ready"))
        XCTAssertEqual(session.stopOwned(expectedToken: f.controller.identity.token), .requested)
        let initial = session.stopWait?.message(linux: true)
        f.clock.value += HvfOwnedRunController.guestGrace + 1
        f.controller.tick()
        session.refreshForceStopTarget()
        let warning = try XCTUnwrap(session.stopWait?.message(linux: true))
        XCTAssertTrue(warning.contains("Save your work before choosing Shut Down Again"))
        XCTAssertTrue(warning.contains("without asking"))
        XCTAssertTrue(session.askWindowsToShutDownAgain())
        XCTAssertEqual(try String(contentsOfFile: session.config.ctlFilePath, encoding: .utf8), "BVQGA shutdown\n")
        XCTAssertEqual(session.stopWait?.message(linux: true), initial)
        XCTAssertTrue(try XCTUnwrap(initial).contains("A retry may ask the guest agent"))
    }

    /// The lines the VMM gets, with its file copy done here and the script run by dash with stand-ins for Linux's tools.
    func testDroppedFilesReachTheUsersDesktopWithoutReplacingAnything() async throws {
        let f = try Owned(inputFile: true); defer { f.clean() }
        let session = try linuxSession(f)
        defer { session.closeLiveInput() }
        session.linuxAgentReady = true
        let files = FileManager.default
        let size = ByteCountFormatter.string(fromByteCount: 7, countStyle: .file)
        let root = URL(fileURLWithPath: f.base.config.evidenceDir).appendingPathComponent("drop")
        let (mac, home, tools) = (root.appendingPathComponent("mac"), root.appendingPathComponent("home"), root.appendingPathComponent("tools"))
        let desktop = home.appendingPathComponent("Desktop")
        for folder in [mac.appendingPathComponent("My.folder/inner"), desktop.appendingPathComponent("My.folder"), tools] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data("new".utf8).write(to: mac.appendingPathComponent("a $x's 한글.txt"))
        let nested = ["CON.txt": "a", "_CON.txt": "b", "report?.txt": "cd"]
        for (name, contents) in nested {
            try Data(contents.utf8).write(to: mac.appendingPathComponent("My.folder/inner/\(name)"))
        }
        try Data("old".utf8).write(to: desktop.appendingPathComponent("a $x's 한글.txt"))
        for (name, body) in ["loginctl": "[ $1 = list-sessions ] && echo 1 || case $4 in Class) echo c=user ;; Remote) echo c=no ;; *) echo c=yes ;; esac",
                             "getent": "echo me:x:1:1::\(home.path):/bin/sh", "runuser": "shift 3; exec \"$@\"",
                             "xdg-user-dir": "echo \"$HOME/Desktop\""] {
            let tool = tools.appendingPathComponent(name)
            try Data("#!/bin/sh\n\(body)\n".utf8).write(to: tool)
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        }

        await session.copyDroppedFiles([mac.appendingPathComponent("a $x's 한글.txt"), mac.appendingPathComponent("My.folder")])?.value
        XCTAssertEqual(session.fileDrops.notice?.text, "Copying to Linux · 4 files, \(size)…")
        let lines = try String(contentsOfFile: session.config.ctlFilePath, encoding: .utf8).split(separator: "\n").map { $0.split(separator: " ").map(String.init) }
        XCTAssertEqual(lines.map { $0[1] }, ["exec", "put", "exec"])
        func text(_ field: String) throws -> String {
            String(decoding: try XCTUnwrap(Data(base64Encoded: field)), as: UTF8.self).replacingOccurrences(of: "/var/tmp", with: root.path)
        }
        var output = ""
        func dash(_ script: String) throws -> Int32 {
            let (process, pipe) = (Process(), Pipe())
            process.standardOutput = pipe
            process.executableURL = URL(fileURLWithPath: "/bin/dash")
            process.arguments = ["-c", script]
            process.environment = ["PATH": "\(tools.path):/usr/bin:/bin", "LC_COLLATE": "C"]
            try process.run()
            output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            return process.terminationStatus
        }
        XCTAssertEqual(try dash(text(lines[0][4])), 0)
        let tar = try XCTUnwrap(Data(base64Encoded: lines[1][4])).withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
        let staged = try text(lines[1][5])
        try files.copyItem(atPath: tar, toPath: staged)
        XCTAssertEqual(try dash(text(lines[2][4])), 0)
        let printed = output

        XCTAssertEqual(try files.contentsOfDirectory(atPath: desktop.path).sorted(),
                       ["My.folder", "My.folder (2)", "a $x's 한글 (2).txt", "a $x's 한글.txt"])
        XCTAssertEqual(try String(contentsOf: desktop.appendingPathComponent("a $x's 한글.txt"), encoding: .utf8), "old")
        XCTAssertEqual(try String(contentsOf: desktop.appendingPathComponent("a $x's 한글 (2).txt"), encoding: .utf8), "new")
        let inner = desktop.appendingPathComponent("My.folder (2)/inner")
        XCTAssertEqual(try files.contentsOfDirectory(atPath: inner.path).sorted(), nested.keys.sorted())
        for (name, contents) in nested {
            XCTAssertEqual(try String(contentsOf: inner.appendingPathComponent(name), encoding: .utf8), contents, name)
        }
        XCTAssertFalse(files.fileExists(atPath: (staged as NSString).deletingLastPathComponent))
        XCTAssertEqual(try dash(text(lines[2][4])), 2, "nothing arrived")

        // A numbered copy still has to fit Linux’s 255-byte name limit.
        let longName = String(repeating: "x", count: 251) + ".txt"
        try Data("old".utf8).write(to: desktop.appendingPathComponent(longName))
        let extra = root.appendingPathComponent("extra")
        try files.createDirectory(at: extra, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: extra.appendingPathComponent(longName))
        let archive = root.appendingPathComponent("extra.tar")
        try HvfLinuxFileDrop.pack(extra, to: archive)
        let commands = try HvfLinuxFileDrop.lines(id: "long-name", tar: archive).map { try text(String($0.split(separator: " ").last!)) }
        XCTAssertEqual(try dash(commands[0]), 0)
        try files.copyItem(atPath: archive.path, toPath: commands[1])
        XCTAssertEqual(try dash(commands[2]), 0)
        let numbered = String(repeating: "x", count: 247) + " (2).txt"
        XCTAssertEqual(try Data(contentsOf: desktop.appendingPathComponent(numbered)), Data("new".utf8))
        XCTAssertEqual(try Data(contentsOf: desktop.appendingPathComponent(longName)), Data("old".utf8))

        // The first move succeeds, but the second fails. Linux must not retry the whole drop at home.
        let mv = tools.appendingPathComponent("mv")
        try Data("#!/bin/sh\nif [ \"$1\" = -n ]; then mkdir \"${0%/*}/moved\" || exit 1; fi\nexec /bin/mv \"$@\"\n".utf8).write(to: mv)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mv.path)
        XCTAssertEqual(try dash(text(lines[0][4])), 0)
        try files.copyItem(atPath: tar, toPath: staged)
        XCTAssertEqual(try dash(text(lines[2][4])), 3)
        try files.removeItem(at: mv)
        let partial = output
        XCTAssertEqual(try String(contentsOf: desktop.appendingPathComponent("My.folder (3)/inner/CON.txt"), encoding: .utf8), "a")
        XCTAssertFalse(files.fileExists(atPath: desktop.appendingPathComponent("a $x's 한글 (3).txt").path))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: home.path), ["Desktop"])

        // A folder takes the numbered name between the check and mv. The drop must
        // not land inside that unrelated folder or claim the desktop copy succeeded.
        let competing = desktop.appendingPathComponent("My.folder (4)")
        try Data("#!/bin/sh\nif [ \"$1\" = -n ]; then mkdir 'My.folder (4)'; fi\nexec /bin/mv \"$@\"\n".utf8).write(to: mv)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mv.path)
        XCTAssertEqual(try dash(text(lines[0][4])), 0)
        try files.copyItem(atPath: tar, toPath: staged)
        XCTAssertEqual(try dash(text(lines[2][4])), 3)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: competing.path), [])
        XCTAssertEqual(try files.contentsOfDirectory(atPath: home.path), ["Desktop"])
        try files.removeItem(at: mv)

        // With the desktop disabled, xdg-user-dir prints the home folder with a trailing slash.
        try Data("#!/bin/sh\necho \"$HOME/\"\n".utf8).write(to: tools.appendingPathComponent("xdg-user-dir"))
        XCTAssertEqual(try dash(text(lines[0][4])), 0)
        try files.copyItem(atPath: tar, toPath: staged)
        XCTAssertEqual(try dash(text(lines[2][4])), 10)
        XCTAssertEqual(try String(contentsOf: home.appendingPathComponent("a $x's 한글.txt"), encoding: .utf8), "new")

        // Linux refuses to write as the user: the files go to a folder nobody else can open.
        let shared = root.appendingPathComponent("bridgevm/\(lines[2][2].prefix(8))")
        for (chown, code) in [("exit 0", Int32(11)), ("exit 1", 12)] {
            for (name, body) in ["runuser": "exit 1", "chown": chown] {
                let tool = tools.appendingPathComponent(name)
                try Data("#!/bin/sh\n\(body)\n".utf8).write(to: tool)
                try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
            }
            XCTAssertEqual(try dash(text(lines[0][4])), 0)
            try files.copyItem(atPath: tar, toPath: staged)
            XCTAssertEqual(try dash(text(lines[2][4])), code)
            let mode = { (path: String) in try files.attributesOfItem(atPath: path)[.posixPermissions] as? Int }
            XCTAssertEqual(try mode(shared.path), 0o700)
            XCTAssertEqual(try mode(shared.appendingPathComponent("a $x's 한글.txt").path), 0o600)
            try files.removeItem(at: shared)
        }

        // A late collision at the fallback path must not nest the private copy there either.
        try Data("#!/bin/sh\nmkdir '\(shared.path)' || exit 1\nexec /bin/mv \"$@\"\n".utf8).write(to: mv)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mv.path)
        XCTAssertEqual(try dash(text(lines[0][4])), 0)
        try files.copyItem(atPath: tar, toPath: staged)
        XCTAssertEqual(try dash(text(lines[2][4])), 1)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: shared.path), [])

        for event in BvAgentEvent.parse(lines: ["BVAGENT CMD BVQGA \(lines[0][2]) exit=0", "| ", "BVAGENT END BVQGA \(lines[0][2])"]) { session.handle(event) }
        XCTAssertEqual(session.fileDrops.notice?.text, "Copying to Linux · 4 files, \(size)…")
        for (copied, shown) in [(3, 3), (10_240, 7)] { // The tar file is larger than what was dropped.
            for event in BvAgentEvent.parse(lines: ["BVQGA progress \(lines[1][2]) bytes=\(copied)"]) { session.handle(event) }
            XCTAssertEqual(session.fileDrops.notice?.text,
                "Copying to Linux · 4 files · \(ByteCountFormatter.string(fromByteCount: Int64(shown), countStyle: .file)) / \(size)")
        }
        for event in BvAgentEvent.parse(lines: ["BVAGENT CMD BVQGA \(lines[2][2]) exit=0"]
            + printed.components(separatedBy: "\n").map { "| " + $0 } + ["BVAGENT END BVQGA \(lines[2][2])"]) { session.handle(event) }
        XCTAssertEqual(session.fileDrops.notice, .init(text: "Copied to the Linux desktop (4 files, \(size)).", failed: false))

        let job = session.fileDrops.begin(in: root.appendingPathComponent("partial"))
        session.fileDrops.staged(job.id, .init(files: 4, bytes: 7), sent: true)
        session.handle(.commandOutput(label: "BVQGA \(job.id)", body: partial))
        XCTAssertEqual(session.fileDrops.notice, .init(
            text: "Some files may have been copied. Check the Linux desktop and your home folder, then copy only the missing files.", failed: true))
    }

    func testCopyPathWritesOnlyTheChosenLinuxFallbackWhileItsNoticeIsCurrent() throws {
        let queue = HvfFileDropQueue()
        queue.linux = true
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var writes: [String] = []
        let view = HvfFileDropNoticeView(drops: queue, writePath: { writes.append($0) })
        let jobs = (1...3).map { _ in queue.begin(in: root) }
        for (job, code) in zip(jobs, [11, 12, 10]) {
            queue.staged(job.id, .init(files: 1), sent: true)
            queue.consume(.commandOutput(label: "BVQGA \(job.id)", body: "path=\(job.staging.path)\ndrop=\(code)"))
        }
        let notice = try XCTUnwrap(queue.notice)
        let paths = jobs.prefix(2).map { "/var/tmp/bridgevm/\($0.id.prefix(8))" }
        XCTAssertEqual(notice.linuxPaths, paths)
        XCTAssertTrue(notice.text.contains("Only root"))
        view.copyLinuxPath(jobs[0].staging.path, from: notice)
        XCTAssertTrue(writes.isEmpty)
        view.copyLinuxPath(paths[1], from: notice)
        XCTAssertEqual(writes, [paths[1]])
        XCTAssertEqual(queue.notice, notice)

        queue.refuse(notice.text) // A matching message alone must never offer a path.
        XCTAssertEqual(queue.notice?.linuxPaths, [])
        view.copyLinuxPath(paths[0], from: notice)
        XCTAssertEqual(writes, [paths[1]])

        let job = queue.begin(in: root)
        queue.staged(job.id, .init(files: 1), sent: true)
        queue.consume(.commandOutput(label: "BVQGA \(job.id)", body: "drop=11"))
        let single = try XCTUnwrap(queue.notice)
        let path = "/var/tmp/bridgevm/\(job.id.prefix(8))"
        XCTAssertEqual(single.linuxPaths, [path])
        view.copyLinuxPath(path, from: single)
        queue.dismiss()
        XCTAssertNil(queue.notice)
        view.copyLinuxPath(path, from: single)
        XCTAssertEqual(writes, [paths[1], path])
    }

    func testSleepingLinuxRefusesDropsEvenIfTheAgentAnsweredBeforeStaging() async throws {
        let f = try Owned(inputFile: true); defer { f.clean() }
        let session = try linuxSession(f)
        defer { session.closeLiveInput() }
        let file = URL(fileURLWithPath: #filePath)
        session.handle(.unknown("BVQGA ready"))
        let staging = try XCTUnwrap(session.copyDroppedFiles([file]))
        session.handle(.unknown("BVSLEEP asleep"))
        await staging.value
        XCTAssertTrue(session.fileDrops.notice?.text.contains("Linux was asleep") == true)
        let retry = session.copyDroppedFiles([file])
        XCTAssertNil(retry)
        await retry?.value
        session.handle(.unknown("BVSLEEP awake"))
        XCTAssertTrue(session.fileDrops.notice?.text.contains("Drop them again") == true)
        XCTAssertFalse(session.fileDrops.notice?.text.contains("Linux is asleep") == true)
        XCTAssertTrue((FileManager.default.contents(atPath: session.config.ctlFilePath) ?? Data()).isEmpty)
    }

    func testACopyEndsWhenLinuxsAgentStaysSilent() async throws {
        let f = try Owned(inputFile: true); defer { f.clean() }
        let session = try linuxSession(f)
        defer { session.closeLiveInput() }
        session.fileDrops.linuxLostSeconds = 0.2
        session.handle(.unknown("BVQGA ready"))
        await session.copyDroppedFiles([URL(fileURLWithPath: #filePath)])?.value
        let copying = session.fileDrops.notice
        session.handle(.unknown("BVQGA lost"))
        session.handle(.unknown("BVQGA ready"))
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(session.fileDrops.notice, copying, "it answered again")
        session.handle(.unknown("BVQGA lost"))
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(session.fileDrops.notice, .init(text: HvfLinuxFileDrop.unconfirmed, failed: true))
    }

    func testRestartPressesThePowerButtonAndOffersAResetOnlyAfterwards() throws {
        let f = try Owned(inputFile: true); defer { f.clean() }
        let session = try linuxSession(f)
        defer { session.closeLiveInput() }
        XCTAssertEqual(session.requestRestart(), .requested(.windowsAsked))
        XCTAssertEqual(session.requestRestart(), .needsResetConfirmation(.windowsHasNotRestarted))
        XCTAssertEqual(session.requestWindowsRestart(), .requested(.windowsAsked))
        let input = URL(fileURLWithPath: f.base.config.evidenceDir).appendingPathComponent("input.ctl")
        XCTAssertEqual(try String(contentsOf: input, encoding: .utf8), "POWERBUTTON restart\nPOWERBUTTON restart\n")
        session.guestBootChanged()
        XCTAssertNil(session.restartRequest)
    }

    func testLinuxRestartAdviceAfterADelayFailedRetryAndShutdown() throws {
        let f = try Owned(inputFile: true); defer { f.clean() }
        let session = try linuxSession(f)
        defer { session.closeLiveInput() }
        session.config.rollback = true
        var now: TimeInterval = 10
        session.ownedStartNow = { now }
        XCTAssertEqual(session.requestRestart(), .requested(.windowsAsked))
        now += 210
        session.poll()
        let advice = try XCTUnwrap(session.restartStatus(nil))
        XCTAssertTrue(advice.contains("within 3 minutes"))
        XCTAssertTrue(advice.contains("discards changes"))
        session.restartFromMenu(tell: { XCTFail($0 ?? "") }) { alert, answer in
            XCTAssertTrue(alert.informativeText.contains(advice))
            XCTAssertTrue(alert.informativeText.contains("unsaved work"))
            answer(.alertFirstButtonReturn) // Cancel
        }
        XCTAssertEqual(session.requestRestart(), .needsResetConfirmation(.windowsHasNotRestarted))
        let input = URL(fileURLWithPath: session.config.evidenceDir).appendingPathComponent("input.ctl")
        let away = input.appendingPathExtension("away")
        try FileManager.default.moveItem(at: input, to: away)
        let refusal = try XCTUnwrap(session.requestWindowsRestart().message)
        XCTAssertEqual(session.restartStatus(refusal), refusal)
        try FileManager.default.moveItem(at: away, to: input)
        session.requestTerminationStop()
        XCTAssertNil(session.restartStatus(refusal))
        XCTAssertEqual(try String(contentsOf: input, encoding: .utf8), "POWERBUTTON restart\nPOWERBUTTON\n")
    }

    func testALinuxVMSuspendsAndSaysItsClockMayBeBehindAfterwards() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        var saved = fixture.config()
        saved.bootMode = HvfLinuxGuest.bootMode
        fixture.save(saved)
        let session = try XCTUnwrap(fixture.library(probe: probe).hvfRuntimeDetailSession(for: saved))
        let evidence = URL(fileURLWithPath: session.config.evidenceDir)
        try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
        try Data().write(to: evidence.appendingPathComponent("input.ctl"))
        session.connectionState = .booting
        session.beginOwnedInputBoot()
        XCTAssertTrue(HvfVirtualMachineMenuState(session: session).suspends)
        XCTAssertEqual(session.requestSuspend(), .requested)
        XCTAssertEqual(session.pause, .suspending)
        session.pauseEnded()
        session.suspendReported("BVSUSPEND resumed ms=900 cpus=4")
        XCTAssertEqual(session.pauseNotice, HvfLinuxGuest.clockNotice)

        XCTAssertFalse(session.askLinuxAgentToShutDown(), "no agent answers")
        session.handle(.unknown("BVQGA ready"))
        XCTAssertFalse(session.serviceStarted, "not Windows' agent")
        XCTAssertEqual(session.pauseNotice, HvfLinuxGuest.clockNotice, "The agent answered but hasn’t set the clock yet")
        XCTAssertTrue(try XCTUnwrap(session.pauseNotice).contains("installed and running"))
        session.handle(.unknown("BVQGA clock set"))
        XCTAssertNil(session.pauseNotice)
        session.handle(.unknown("BVQGA clock behind"))
        XCTAssertEqual(session.pauseNotice, HvfLinuxGuest.clockNotice, "after the Mac slept")
        session.handle(.unknown("BVQGA clock set"))
        XCTAssertTrue(session.askLinuxAgentToShutDown())
        XCTAssertEqual(try String(contentsOfFile: session.config.ctlFilePath, encoding: .utf8), "BVQGA shutdown\n")
        XCTAssertTrue(session.sendLiveControl("BVCLIPSYNC off", verb: "BVCLIPSYNC"))
        XCTAssertEqual(try String(contentsOfFile: session.config.ctlFilePath, encoding: .utf8), "BVQGA shutdown\nBVCLIPSYNC off\n")
        session.guestBootChanged()
        XCTAssertFalse(session.linuxAgentReady)
    }

    func testSleepingLinuxDoesNotOfferOrQueueControlAltDelete() throws {
        let f = try Owned(inputFile: true); defer { f.clean() }
        let session = try linuxSession(f)
        defer { session.closeLiveInput() }
        let display = HvfDisplayWindowState(session: session)
        let input = URL(fileURLWithPath: session.config.evidenceDir).appendingPathComponent("input.ctl")
        XCTAssertTrue(HvfVirtualMachineMenuState(session: session).sendsKeys)
        session.handle(.unknown("BVSLEEP asleep"))
        let menu = HvfVirtualMachineMenuState(session: session)
        XCTAssertFalse(menu.sendsKeys)
        XCTAssertTrue(menu.restarts && menu.stops)
        display.perform(.ctrlAltDelete) // The menu could already have been open.
        XCTAssertTrue(try Data(contentsOf: input).isEmpty)
        XCTAssertTrue(session.sendKey("enter"))
        session.handle(.unknown("BVSLEEP awake"))
        XCTAssertTrue(HvfVirtualMachineMenuState(session: session).sendsKeys)
        display.perform(.ctrlAltDelete)
        XCTAssertEqual(try String(contentsOf: input, encoding: .utf8), "KEY enter\nKEY ctrl+alt+delete\n")
    }

    /// The display is dark or frozen then, and only a press ends it.
    func testASleepingLinuxSaysHowToWakeItUntilItIsAwakeOrRestarts() throws {
        let spoken = HvfNoticeAnnouncement.post
        HvfNoticeAnnouncement.post = { _ in }
        defer { HvfNoticeAnnouncement.post = spoken }
        let f = try Owned(inputFile: true); defer { f.clean() }
        let session = try linuxSession(f)
        defer { session.closeLiveInput() }
        let host = NSHostingView(rootView: HvfAsleepDisplayOverlay(session: session))
        func shown() -> Bool {
            host.rootView = HvfAsleepDisplayOverlay(session: session)
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height > 0
        }
        XCTAssertFalse(shown())
        session.handle(.unknown("BVSLEEP asleep"))
        XCTAssertTrue(shown())
        XCTAssertTrue(try XCTUnwrap(session.dashboardWakeNotice).contains("Open Display"))
        session.handle(.unknown("BVPAUSE paused"))
        XCTAssertNil(session.dashboardWakeNotice)
        session.handle(.unknown("BVPAUSE resumed ms=10"))
        XCTAssertNotNil(session.dashboardWakeNotice, "Resume does not wake Linux")
        XCTAssertTrue(session.sendKey("enter"), "the key that wakes it")
        session.handle(.unknown("BVSLEEP awake"))
        XCTAssertFalse(shown())
        XCTAssertNil(session.dashboardWakeNotice)
        session.handle(.unknown("BVSLEEP asleep"))
        session.guestBootChanged()
        XCTAssertFalse(shown())
        XCTAssertNil(session.dashboardWakeNotice)
    }

    /// Nothing else sends it: Windows' size goes again when its agent starts.
    func testTheWindowSizeGoesAgainAfterLinuxRestarts() {
        var resize = HvfDisplayResizeRequest()
        resize.viewResized(to: .init(points: CGSize(width: 1440, height: 900), scale: 1), at: 0)
        guard let size = resize.take(at: 1) else { return XCTFail("the first size") }
        resize.didSend(size)
        resize.deviceRestarted(dueAt: 11)
        XCTAssertNil(resize.take(at: 10), "before the new helper reads its input")
        XCTAssertEqual(resize.take(at: 11), size)
    }

    func testLinuxStorageAndSnapshotNoticesKeepTheNamesTheUserChose() {
        let volume = "Windows SSD"
        let message = HvfLinuxGuest.text(HvfEngineSession.fullDriveNotice(volume), linux: true)
        XCTAssertTrue(message.hasPrefix("Linux is paused because “Windows SSD”"), message)
        let low = HvfLinuxGuest.text(HvfLowSpaceNotice.text(free: 42, drive: volume), linux: true)
        XCTAssertTrue(low.contains("“Windows SSD”. Linux pauses"), low)
        let label = "Before Windows update — Linux keys"
        let progress = "Checking the saved disk and boot settings for “\(label)”…"
        XCTAssertEqual(HvfLinuxGuest.text(progress, linux: true), progress)
    }

    func testLinuxWordingPreservesTheWindowsKeyName() {
        XCTAssertEqual(HvfLinuxGuest.text("Windows waits. The Windows key opens it.", linux: true),
                       "Linux waits. The Windows key opens it.")
    }

    func testChoosingLinuxNamesTheVMUnlessTheUserDid() {
        var draft = NewVMDraft()
        draft.kind = .linux
        XCTAssertEqual(draft.name, "Linux")
        draft.kind = .importDisk
        XCTAssertEqual(draft.name, "Windows 11")
        draft.name = "Work"
        draft.kind = .linux
        XCTAssertEqual(draft.name, "Work")
    }
}
