import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfDataDisksTests: XCTestCase {
    private func diskArguments(_ config: HvfEngineConfig) -> [String] {
        let args = config.runnerArguments(manifestPath: "m", runnerPath: "r", firmwareCodePath: "f", probePath: "p")
        return args.indices.filter { args[$0] == "--helper-data-disk" }.map { args[$0 + 1] }
    }

    func testLinuxAddsAnUnformattedDataDiskAndReportsAMissingOne() async throws {
        let f = try HvfRuntimeSessionStoreFixture(); defer { f.clean() }
        var saved = f.config(); saved.bootMode = HvfLinuxGuest.bootMode; f.save(saved)
        let disks = URL(fileURLWithPath: saved.bundlePath).appendingPathComponent("disks")
        try FileManager.default.createDirectory(at: disks, withIntermediateDirectories: true)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        XCTAssertNil(session.addDataDisk(gib: 1))
        let file = disks.appendingPathComponent("data-1.raw")
        XCTAssertTrue(HvfDataDisks.isUnwritten(file))
        XCTAssertEqual(diskArguments(session.config), [file.path])
        session.handle(.unknown("BVDATADISK attached: \(file.path) (NSID 3)"))
        await session.formatNewDataDisks(runner: { _, _ in XCTFail("Linux must not receive a Windows format request"); return ("", 0) })?.value
        session.connectionState = .booting
        XCTAssertTrue(session.addDataDisk(gib: 1)?.contains("Linux") == true)
        session.handle(.unknown("BVDATADISK off: \(file.path): in use"))
        XCTAssertTrue(session.dataDiskNotice?.hasPrefix("Linux started without data disk 1") == true)
    }

    /// An empty file on exFAT changes its inode when it gets space. BRIDGEVM_TEST_EXFAT_VOLUME names such a volume.
    func testAnAddedDiskIsKnownAgainOnAnExFATDrive() throws {
        guard let volume = ProcessInfo.processInfo.environment["BRIDGEVM_TEST_EXFAT_VOLUME"] else {
            throw XCTSkip("needs a mounted exFAT volume")
        }
        let url = URL(fileURLWithPath: volume).appendingPathComponent("data-\(UUID().uuidString).raw")
        defer { unlink(url.path) }
        let created = try HvfDataDisks.create(at: url, gib: 1)
        XCTAssertEqual(HvfDataDisks.removal(at: url), created)
        XCTAssertEqual(HvfDataDisks.bytes(url), 1 << 30)
    }

    func testAnAddedDiskIsSavedLaunchedAndRemovedToTheTrash() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let disks = URL(fileURLWithPath: saved.bundlePath).appendingPathComponent("disks")
        try FileManager.default.createDirectory(at: disks, withIntermediateDirectories: true)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        XCTAssertEqual(diskArguments(session.config), [])

        // A stray file is never replaced.
        try Data("keep".utf8).write(to: disks.appendingPathComponent("data-1.raw"))
        XCTAssertNil(session.addDataDisk(gib: 2))
        let disk = disks.appendingPathComponent("data-2.raw")
        XCTAssertEqual(HvfDataDisks.bytes(disk), 2 << 30)
        XCTAssertTrue(HvfDataDisks.isUnwritten(disk))
        XCTAssertEqual(try Data(contentsOf: disks.appendingPathComponent("data-1.raw")), Data("keep".utf8))
        let latest = library.latestConfiguration(for: saved)
        XCTAssertEqual(latest.dataDisks, ["data-2.raw"])
        XCTAssertEqual(diskArguments(session.config), [disk.path])
        XCTAssertEqual(diskArguments(try XCTUnwrap(HvfEngineConfig.libraryVM(latest, rootURL: library.rootURL))), [disk.path])

        // A copy of the VM has its own copy of the disk.
        let copy = latest.windowsCloneRegistration(slug: "copy", name: "Copy", bundle: URL(fileURLWithPath: "/lib/copy/bundle"))
        XCTAssertEqual(diskArguments(try XCTUnwrap(HvfEngineConfig.libraryVM(copy, rootURL: library.rootURL))), ["/lib/copy/bundle/disks/data-2.raw"])

        // A save that fails leaves no file behind; a running VM keeps its disks.
        XCTAssertNotNil(session.addDataDisk(gib: 1, publish: { _, _ in .notPublished(CocoaError(.fileWriteOutOfSpace)) }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: disks.appendingPathComponent("data-3.raw").path))
        session.connectionState = .booting
        XCTAssertNotNil(session.addDataDisk(gib: 1))
        let action = try XCTUnwrap(HvfDataDisks.removal(at: disk))
        XCTAssertNotNil(session.removeDataDisk("data-2.raw", action: action))
        XCTAssertEqual(library.latestConfiguration(for: saved).dataDisks, ["data-2.raw"])
        session.connectionState = .stopped

        var trashed: [URL] = []
        XCTAssertNil(session.removeDataDisk("data-2.raw", action: action, trash: { trashed.append($0) }))
        XCTAssertEqual(trashed.map(\.path), [disk.path])
        XCTAssertNil(library.latestConfiguration(for: saved).dataDisks)
        XCTAssertEqual(diskArguments(session.config), [])
    }

    func testMissingDiskIsNotSilentlyRemovedOrReplaced() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        var saved = fixture.config()
        saved.dataDisks = ["data-1.raw"]
        fixture.save(saved)
        let disk = HvfDataDisks.url("data-1.raw", bundlePath: saved.bundlePath)
        XCTAssertNil(HvfDataDisks.removal(at: disk), "The whole disks folder is unavailable")
        try FileManager.default.createDirectory(at: disk.deletingLastPathComponent(), withIntermediateDirectories: true)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        try Data([42]).write(to: disk)
        let trash = try XCTUnwrap(HvfDataDisks.removal(at: disk))
        try FileManager.default.removeItem(at: disk)
        let message = session.removeDataDisk("data-1.raw", action: trash, trash: { _ in XCTFail("nothing to trash") })
        XCTAssertTrue(message?.contains("restore the file") == true)
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: fixture.root, id: saved.slug), saved)
        XCTAssertNil(session.addDataDisk(gib: 1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: disk.path))
        XCTAssertEqual(library.latestConfiguration(for: saved).dataDisks, ["data-1.raw", "data-2.raw"])

        let forget = try XCTUnwrap(HvfDataDisks.removal(at: disk))
        try Data([42]).write(to: disk)
        XCTAssertNotNil(session.removeDataDisk("data-1.raw", action: forget, trash: { _ in XCTFail("disk came back") }))
        XCTAssertEqual(try Data(contentsOf: disk), Data([42]))
        XCTAssertEqual(library.latestConfiguration(for: saved).dataDisks, ["data-1.raw", "data-2.raw"])
        try FileManager.default.removeItem(at: disk)
        XCTAssertNil(session.removeDataDisk("data-1.raw", action: .forget, trash: { _ in XCTFail("nothing to trash") }))
        XCTAssertEqual(library.latestConfiguration(for: saved).dataDisks, ["data-2.raw"])
    }

    func testFailedAddAndConfirmedRemovalDoNotDiscardAReplacementDisk() throws {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        let saved = f.config(); f.save(saved)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let fm = FileManager.default
        let disk = HvfDataDisks.url("data-1.raw", bundlePath: saved.bundlePath)
        let folder = disk.deletingLastPathComponent()
        XCTAssertNotNil(session.addDataDisk(gib: 1), "unavailable disk folder")
        XCTAssertTrue(session.config.dataDisks.isEmpty)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let returned = Data("restored data".utf8)
        let message = session.addDataDisk(gib: 1, publish: { _, _ in
            try? fm.moveItem(at: disk, to: f.root.appendingPathComponent("offline"))
            try? returned.write(to: disk)
            return .notPublished(CocoaError(.fileWriteOutOfSpace))
        })
        XCTAssertNotNil(message)
        XCTAssertEqual(try Data(contentsOf: disk), returned)
        XCTAssertNil(try NativeLibraryReader.readConfig(rootURL: f.root, id: saved.slug).dataDisks)

        try? fm.removeItem(at: disk)
        XCTAssertNil(session.addDataDisk(gib: 1))
        let action = try XCTUnwrap(HvfDataDisks.removal(at: disk))
        try fm.moveItem(at: disk, to: f.root.appendingPathComponent("previous"))
        try returned.write(to: disk)
        let warning = session.removeDataDisk("data-1.raw", action: action, trash: {
            try fm.moveItem(at: $0, to: f.root.appendingPathComponent("mock-trash"))
        })
        XCTAssertNotNil(warning)
        XCTAssertEqual(try Data(contentsOf: disk), returned)
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: f.root, id: saved.slug).dataDisks, ["data-1.raw"])
        XCTAssertEqual(session.config.dataDisks, [disk.path])
        let reopened = f.library(probe: HvfClipboardSyncProbe())
        let again = try XCTUnwrap(reopened.hvfRuntimeDetailSession(for: saved))
        XCTAssertEqual(again.config.dataDisks, [disk.path])
        let current = try XCTUnwrap(HvfDataDisks.removal(at: disk))
        XCTAssertNotNil(again.removeDataDisk("data-1.raw", action: current, publish: { bytes, registration in
            let outcome = VMRegistrationWriter.commit(bytes, to: registration)
            try? Data([42]).write(to: disk, options: .atomic)
            return outcome
        }, trash: { _ in XCTFail("Replaced during save") }))
        XCTAssertEqual(try Data(contentsOf: disk), Data([42]))
        XCTAssertTrue(again.config.dataDisks.isEmpty)
        XCTAssertNil(try NativeLibraryReader.readConfig(rootURL: f.root, id: saved.slug).dataDisks)
    }

    func testAHandEditedNameOutsideTheVMsFolderIsLeftOut() {
        XCTAssertEqual(HvfDataDisks.names(["../../other/disk.raw", "/etc/hosts", "data-1.raw", "data-1.raw", "hvf-target.raw"]), ["data-1.raw"])
    }

    func testMissingDiskNoticeUsesTheFilenameNotTheParentFolder() {
        let line = "BVDATADISK off: /Backups/data-99.raw: old VM/disks/data-2.raw: No such file or directory (os error 2)"
        XCTAssertTrue(HvfDataDisks.offNotice(line)?.hasPrefix("Windows started without data disk 2 ") == true)
    }

    /// Only a disk nothing was ever written to is offered to Windows for formatting.
    func testOnlyAnUnwrittenDiskIsFormattedAndItsDriveIsShown() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let session = try XCTUnwrap(fixture.library(probe: probe).hvfRuntimeDetailSession(for: saved))
        let blank = fixture.root.appendingPathComponent("a (1) blank.raw"), used = fixture.root.appendingPathComponent("used.raw")
        try HvfDataDisks.create(at: blank, gib: 1)
        try HvfDataDisks.create(at: used, gib: 1)
        let file = try FileHandle(forWritingTo: used)
        try file.write(contentsOf: Data(repeating: 1, count: 1 << 20)); try file.synchronize(); try file.close()
        session.handle(.unknown("BVDATADISK attached: \(used.path) (NSID 3)"))
        XCTAssertNil(session.formatNewDataDisks(runner: { _, _ in XCTFail("formatted a used disk"); return ("", 0) }))
        session.handle(.unknown("BVDATADISK attached: \(blank.path) (NSID 4)"))

        var script = ""
        await session.formatNewDataDisks(runner: { command, _ in
            let encoded = command.split(separator: " ").last.map(String.init) ?? ""
            script = Data(base64Encoded: encoded).flatMap { String(data: $0, encoding: .utf16LittleEndian) } ?? ""
            return ("BVDATAFORMAT ok E\r\n", 0)
        })?.value
        // The ID Windows showed for NSID 3 ends in 33 (live run); this is NSID 4, and only it.
        XCTAssertTrue(script.contains("@('eui.427269646765564D2D4E564D654E5334')"), script)
        XCTAssertTrue(script.contains("-eq 'RAW'"))
        XCTAssertEqual(session.dataDiskNotice, "The new disk is ready in Windows as drive E:")

        session.handle(.unknown("BVDATADISK off: /vm/disks/data-2.raw: No such file or directory (os error 2)"))
        XCTAssertEqual(session.dataDiskNotice?.hasPrefix("Windows started without data disk 2"), true)
    }
}
