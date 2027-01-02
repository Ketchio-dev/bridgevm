import Foundation
import XCTest
@testable import BridgeVMControl

/// Duplicate and Move to another drive copy the whole bundle. With too little room there, the copy ran
/// until it filled that drive (pausing any VM running from it), then failed with a sentence that read as
/// if the VM had broken.
@MainActor
final class LibraryCopySpaceTests: XCTestCase {
    func testDuplicateDoesNotRecreateADisconnectedFolderOrNestCopiesInsideAnotherVM() async throws {
        let f = try LibraryMoveSelectionFixture()
        let missing = f.assets.destinationParent
        let calls = LibraryCopySpaceCalls()
        // A second registration added after the library was opened, with a bundle on another path.
        var external = f.other
        external.id = "external"
        let bundle = f.assets.root.appendingPathComponent("external.vmbridge")
        external.bundlePath = bundle.path
        XCTAssertTrue(VMLibrary.save(external, rootURL: f.assets.libraryRoot))
        let logs = bundle.appendingPathComponent("logs/hvf/ramfb")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let alias = f.assets.root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: logs)
        for folder in [missing, f.assets.libraryRoot.appendingPathComponent(f.other.slug), alias] {
            f.library.cloneError = nil
            f.library.cloneWindowsHVF(f.source, name: "copy", storageDir: folder, operation: { _, _, _ in
                calls.count += 1; return nil
            })
            try await f.finish()
            XCTAssertTrue(f.library.cloneError?.contains("folder") == true)
        }
        XCTAssertEqual(calls.count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
        try f.assets.assertReadable(f.source)
    }

    func testACopyThatRunsOutOfSpaceDoesNotPublishAPartialDuplicate() async throws {
        let drive = try LibraryCopySpaceDrive()
        defer { drive.detach() }
        let f = try LibraryMoveSelectionFixture(), keys = VTPMDeletionTestKeyStore()
        let large = URL(fileURLWithPath: f.source.bundlePath).appendingPathComponent("disks/data-1.raw")
        try Data(repeating: 42, count: 18 << 20).write(to: large)
        let folder = drive.mount
        f.library.cloneWindowsHVF(f.source, name: "copy", storageDir: folder, operation: { name, source, library in
            HvfProtectedTransfers.clone(name: name, template: source, libraryRoot: library, storageDir: folder, keyStore: keys)
        }, available: { _ in 1 << 40 }) // The free space reported at preflight is no longer available.
        try await f.finish()
        XCTAssertNotNil(f.library.cloneError)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("copy").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.assets.libraryRoot.appendingPathComponent("copy").path))
        XCTAssertTrue(keys.calls.isEmpty)
        try f.assets.assertReadable(f.source)
        XCTAssertEqual(try Data(contentsOf: large), Data(repeating: 42, count: 18 << 20))
    }

    func testDuplicatePreflightAndActualCopyBothSkipHistoryOnAnotherDrive() async throws {
        let drive = try LibraryCopySpaceDrive(); defer { drive.detach() }
        let f = try LibraryMoveSelectionFixture(), keys = VTPMDeletionTestKeyStore()
        let bundle = URL(fileURLWithPath: f.source.bundlePath)
        let snapshots = HvfWindowsSnapshotStore.directory(bundle: bundle)
        try FileManager.default.createDirectory(at: snapshots, withIntermediateDirectories: true)
        let memory = snapshots.appendingPathComponent("then.snapshot.state")
        try Data(repeating: 42, count: 18 << 20).write(to: memory)
        let folder = drive.mount
        let available: @Sendable (URL) -> Int64? = { _ in HvfImportSpace.margin + (2 << 20) }
        XCTAssertNotNil(HvfImportSpace.refusal(copying: bundle, into: folder, moving: false, available: available))
        f.library.cloneWindowsHVF(f.source, name: "copy", storageDir: folder, includeSnapshots: false, operation: { name, source, library in
            HvfProtectedTransfers.clone(name: name, template: source, libraryRoot: library, storageDir: folder,
                job: VMCloneJob(omittingSnapshotsIn: bundle), keyStore: keys)
        }, available: available)
        try await f.finish()
        XCTAssertNil(f.library.cloneError)
        let copy = try NativeLibraryReader.readConfig(rootURL: f.assets.libraryRoot, id: "copy")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(copy.diskPath))), f.assets.diskBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("copy/bundle.vmbridge/metadata/snapshots/then.snapshot.state").path))
        XCTAssertEqual(try Data(contentsOf: memory).count, 18 << 20)
        try f.assets.assertReadable(f.source)
    }

    func testDuplicateRegistersAnIndependentCopyOnTheChosenDrive() async throws {
        let drive = try LibraryCopySpaceDrive()
        defer { drive.detach() }
        let f = try LibraryMoveSelectionFixture()
        let keys = VTPMDeletionTestKeyStore()
        let folder = drive.mount
        f.library.cloneWindowsHVF(f.source, name: "copy", storageDir: folder, operation: { name, source, library in
            HvfProtectedTransfers.clone(name: name, template: source, libraryRoot: library, storageDir: folder, keyStore: keys)
        }, available: { _ in 1 << 40 })
        try await f.finish()
        XCTAssertNil(f.library.cloneError)
        XCTAssertEqual(f.library.selectedID, "copy")
        let copy = try NativeLibraryReader.readConfig(rootURL: f.assets.libraryRoot, id: "copy")
        let bundle = folder.appendingPathComponent("copy/bundle.vmbridge")
        XCTAssertEqual(copy.bundlePath, bundle.path)
        let disk = URL(fileURLWithPath: try XCTUnwrap(copy.diskPath))
        XCTAssertEqual(disk.path, bundle.appendingPathComponent("disks/hvf-target.raw").path)
        XCTAssertEqual(try Data(contentsOf: disk), f.assets.diskBytes)
        XCTAssertEqual(try Data(contentsOf: bundle.appendingPathComponent("metadata/hvf-vars.fd")), f.assets.varsBytes)
        XCTAssertEqual(keys.calls, ["read copy", "delete copy"])
        try Data("changed".utf8).write(to: disk)
        try f.assets.assertReadable(f.source)
    }

    func testDataDiskOnANonsparseDriveNeedsTheWholeSizeAndManualSetup() throws {
        let drive = try LibraryCopySpaceDrive()
        defer { drive.detach() }
        let f = try HvfRuntimeSessionStoreFixture(); defer { f.clean() }
        var saved = f.config()
        let bundle = drive.mount.appendingPathComponent("windows/bundle")
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("disks"), withIntermediateDirectories: true)
        saved.bundlePath = bundle.path
        f.save(saved)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let message = try XCTUnwrap(session.addDataDisk(gib: 1))
        XCTAssertTrue(message.contains(LibraryCopySpaceDrive.name), message)
        XCTAssertTrue(message.contains("1 GiB"), message)
        XCTAssertTrue(session.config.dataDisks.isEmpty)
        let file = bundle.appendingPathComponent("disks/data-1.raw")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let windows = HvfDataDiskSettings.newDiskNote(linux: false, directory: file.deletingLastPathComponent())
        XCTAssertTrue(windows.contains("full disk size") && windows.contains("Disk Management"), windows)
        XCTAssertFalse(windows.contains("Guest Tools"))
        let linux = HvfDataDiskSettings.newDiskNote(linux: true, directory: file.deletingLastPathComponent())
        XCTAssertTrue(linux.contains("full disk size") && linux.contains("Linux"), linux)
        // A blank, allocated file cannot be distinguished from a used disk by its block count.
        try Data(count: 4096).write(to: file)
        XCTAssertFalse(HvfDataDisks.isUnwritten(file))
    }

    func testLinuxInstallerWarnsBeforeCreatingAFullSizeDiskOnANonsparseDrive() throws {
        let drive = try LibraryCopySpaceDrive()
        defer { drive.detach() }
        let f = try FirstRunImportTransactionFixture(); defer { f.remove() }
        try (Data(count: 0x8001) + Data("CD001".utf8)).write(to: f.disk)
        let inputs = FirstRunImport.Inputs(displayName: "Live", diskPath: f.disk.path, memMiB: 4096,
            cpuCount: 2, linux: true, expectsInstaller: true, diskGiB: 16, storageDir: drive.mount)
        let result = FirstRunImportWorker.run(inputs, libraryRoot: f.library)
        guard case .failed(let message) = result else { return XCTFail("16 GiB cannot fit in 16 MiB") }
        XCTAssertTrue(message.contains(LibraryCopySpaceDrive.name), message)
        XCTAssertTrue(message.contains("16 GiB"), message)
        XCTAssertFalse(FileManager.default.fileExists(atPath: drive.mount.appendingPathComponent("live").path))
        XCTAssertTrue(VMLibrary.list(rootURL: f.library).isEmpty)
    }

    func testMoveAndDuplicateAcrossDrivesSayTheDriveIsFullBeforeCopying() async throws {
        let drive = try LibraryCopySpaceDrive()
        defer { drive.detach() }
        let f = try LibraryMoveSelectionFixture()
        let none: @Sendable (URL) -> Int64? = { _ in 0 }
        let plenty: @Sendable (URL) -> Int64? = { _ in 1 << 40 }
        let onDrive = drive.mount.appendingPathComponent("bundle.vmbridge")

        // A duplicate can go directly to the other drive, even if the library would allow an APFS clone.
        let calls = LibraryCopySpaceCalls()
        let operation: LibraryCloneOperation = { _, _, _ in calls.count += 1; return nil }
        f.library.cloneWindowsHVF(f.source, name: "copy", storageDir: drive.mount, operation: operation, available: none)
        try await f.finish()
        XCTAssertEqual(calls.count, 0)
        XCTAssertTrue(f.library.cloneError?.contains(LibraryCopySpaceDrive.name) == true)
        f.library.cloneError = nil

        f.library.moveWindowsHVFBundle(f.source, to: drive.mount, available: none)
        try await f.finish()
        XCTAssertEqual(f.library.moveError, "“\(LibraryCopySpaceDrive.name)” doesn’t have enough free space for this VM. Free up space, or choose another drive.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: onDrive.path), "nothing is copied")
        try f.assets.assertReadable(f.source)
        XCTAssertFalse(VMRelocationJournal.isPending(f.source, rootURL: f.assets.libraryRoot))

        f.library.moveError = nil
        f.library.moveWindowsHVFBundle(f.source, to: drive.mount, available: plenty)
        try await f.finish()
        XCTAssertNil(f.library.moveError)
        let moved = try XCTUnwrap(f.library.vms.first { $0.slug == f.source.slug })
        XCTAssertEqual(moved.bundlePath, onDrive.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.source.bundlePath))

        // With no custom folder, Duplicate copies back to the library's drive.
        f.library.cloneWindowsHVF(moved, name: "copy", operation: operation, available: none)
        try await f.finish()
        let library = try XCTUnwrap(f.assets.libraryRoot.resourceValues(forKeys: [.volumeNameKey]).volumeName)
        XCTAssertEqual(f.library.cloneError, "“\(library)” doesn’t have enough free space for a copy of this VM. Free up space, then try again.")
        XCTAssertEqual(calls.count, 0, "nothing is copied")

        f.library.cloneError = nil
        f.library.cloneWindowsHVF(moved, name: "copy", operation: operation, available: plenty)
        try await f.finish()
        XCTAssertEqual(calls.count, 1)
        XCTAssertFalse(f.library.cloneError?.contains("free space for a copy of this VM") ?? false)
    }
}

private final class LibraryCopySpaceCalls: @unchecked Sendable { var count = 0 }

/// A small HFS+ disk image: a real second drive, and one that can't hold sparse files.
private final class LibraryCopySpaceDrive {
    static let name = "BridgeVM Copy Space Test"
    let root: URL
    let mount: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("bv-copy-space-\(UUID().uuidString)", isDirectory: true)
        mount = root.appendingPathComponent("drive", isDirectory: true)
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        // On hosted macOS 15 a single create failed between successful identical
        // calls. Retry only fixture creation, not the attach or the copy under test.
        var image = root.appendingPathComponent("drive.dmg")
        let create = ["create", "-size", "16m", "-fs", "HFS+", "-volname", Self.name, "-o"]
        do {
            try Self.hdiutil(create + [image.path])
        } catch {
            image = root.appendingPathComponent("retry.dmg")
            try Self.hdiutil(create + [image.path])
        }
        try Self.hdiutil(["attach", "-quiet", "-nobrowse", "-noverify", "-noautofsck", "-mountpoint", mount.path, image.path])
    }

    func detach() {
        if (try? Self.hdiutil(["detach", "-quiet", mount.path])) == nil {
            try? Self.hdiutil(["detach", "-quiet", "-force", mount.path])
        }
        try? FileManager.default.removeItem(at: root)
    }

    private static func hdiutil(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "hdiutil", code: Int(process.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: arguments.joined(separator: " ")])
        }
    }
}
