import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfDataDiskImportTests: XCTestCase {
    private func prepare(_ session: HvfEngineSession, vm: VMConfig) throws -> URL {
        let folder = URL(fileURLWithPath: vm.bundlePath).appendingPathComponent("disks")
        let helper = session.repoRoot.appendingPathComponent("target/release/examples/snapshot_pair_cli")
        for directory in [folder, helper.deletingLastPathComponent()] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try FileManager.default.copyItem(at: HvfMediaImportTestSupport.helper, to: helper)
        return folder
    }

    func testExportedDataDiskImportsIntoItsOwnFreeSlotWithoutReplacingAnotherFile() async throws {
        let f = try HvfRuntimeSessionStoreFixture(); defer { f.clean() }
        var vm = f.config(); vm.dataDisks = ["data-1.raw"]; vm.bootMode = HvfLinuxGuest.bootMode; f.save(vm)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: vm))
        let folder = try prepare(session, vm: vm)
        let first = folder.appendingPathComponent("data-1.raw"), stray = folder.appendingPathComponent("data-2.raw")
        let link = folder.appendingPathComponent("data-3.raw"), offline = f.root.appendingPathComponent("offline.raw")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: offline)
        let payload = Data(repeating: 127, count: 512 * 11)
        try payload.write(to: first)
        try Data([7]).write(to: stray)
        let id = try XCTUnwrap(HvfDataDisks.removal(at: first))
        await session.exportDataDisk("data-1.raw", identity: id, to: f.root)?.value
        let backup = f.root.appendingPathComponent("windows-data-1.raw")
        XCTAssertEqual(try Data(contentsOf: backup), payload)
        let task = try XCTUnwrap(session.importDataDisk(backup, for: vm))
        XCTAssertTrue(library.vmPreparationInProgress)
        XCTAssertFalse(session.machineSettingsEditable)
        XCTAssertNil(session.importDataDisk(backup, for: vm))
        await task.value
        XCTAssertFalse(library.vmPreparationInProgress)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), offline.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: offline.path))
        let copy = folder.appendingPathComponent("data-4.raw")
        XCTAssertEqual(library.latestConfiguration(for: vm).dataDisks, ["data-1.raw", "data-4.raw"], session.dataDiskTransferStatus ?? "")
        XCTAssertEqual(session.config.dataDisks, [first.path, copy.path])
        XCTAssertEqual(try Data(contentsOf: copy), payload)
        try Data([9]).write(to: copy)
        XCTAssertEqual(try Data(contentsOf: stray), Data([7]))
        XCTAssertEqual(try Data(contentsOf: first), payload)
        XCTAssertEqual(try Data(contentsOf: backup), payload)
        XCTAssertNil(session.importDataDisk(backup, for: vm), "An old picker cannot overwrite the new disk list")
    }

    func testFinderLockedBackupStaysLockedButItsPrivateCopyIsWritable() async throws {
        let f = try HvfRuntimeSessionStoreFixture(); defer { f.clean() }
        let vm = f.config(); f.save(vm)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: vm))
        let folder = try prepare(session, vm: vm)
        let source = f.root.appendingPathComponent("saved.raw")
        let bytes = Data(repeating: 7, count: 4096)
        try bytes.write(to: source)
        XCTAssertEqual(chflags(source.path, UInt32(UF_IMMUTABLE)), 0)
        defer {
            // Also clean up an inherited lock if the regression leaves a hidden staging copy.
            _ = chflags(source.path, 0)
            for name in (try? FileManager.default.subpathsOfDirectory(atPath: folder.path)) ?? [] {
                _ = chflags(folder.appendingPathComponent(name).path, 0)
            }
        }
        await session.importDataDisk(source, for: vm)?.value
        XCTAssertEqual(library.latestConfiguration(for: vm).dataDisks, ["data-1.raw"], session.dataDiskTransferStatus ?? "")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["data-1.raw"])
        let copy = folder.appendingPathComponent("data-1.raw")
        XCTAssertEqual(try Data(contentsOf: copy), bytes)
        let handle = try FileHandle(forWritingTo: copy)
        try handle.write(contentsOf: Data([9])); try handle.close()
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: source.path)[.immutable] as? Bool, true)
    }

    func testSparseImportCannotTriggerWindowsBlankDiskFormatting() async throws {
        let f = try HvfRuntimeSessionStoreFixture(); defer { f.clean() }
        let vm = f.config(); f.save(vm)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: vm))
        let folder = try prepare(session, vm: vm)
        let raw = f.root.appendingPathComponent("empty.raw")
        try HvfDataDisks.create(at: raw, gib: 1)
        await session.importDataDisk(raw, for: vm)?.value
        let copy = folder.appendingPathComponent("data-1.raw")
        XCTAssertEqual(library.latestConfiguration(for: vm).dataDisks, ["data-1.raw"], session.dataDiskTransferStatus ?? "")
        XCTAssertEqual(HvfDataDisks.bytes(copy), 1 << 30)
        XCTAssertTrue(HvfDataDisks.isUnwritten(raw))
        XCTAssertFalse(HvfDataDisks.isUnwritten(copy))
        session.dataDiskReported("BVDATADISK attached: \(copy.path) (NSID 3)")
        XCTAssertNil(session.formatNewDataDisks(runner: { _, _ in XCTFail("must not format an import"); return ("", 0) }))
        let file = try FileHandle(forReadingFrom: copy); defer { try? file.close() }
        XCTAssertEqual(try file.read(upToCount: 512), Data(count: 512))
    }

    func testCancellationInvalidDisksAndFailedRegistrationLeaveNoAttachedOrStagedFiles() async throws {
        let f = try HvfRuntimeSessionStoreFixture(); defer { f.clean() }
        let vm = f.config(); f.save(vm)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: vm))
        let folder = try prepare(session, vm: vm)
        let raw = f.root.appendingPathComponent("saved.raw")
        let registration = try Data(contentsOf: f.registration(vm))
        for data in [Data(count: 513), Data("vhdxfile".utf8) + Data(count: 504)] {
            try data.write(to: raw)
            await session.importDataDisk(raw, for: vm)?.value
            XCTAssertTrue(session.dataDiskTransferStatus?.contains("standalone") == true)
        }
        let payload = Data(repeating: 5, count: 1024)
        try payload.write(to: raw)
        let task = try XCTUnwrap(session.importDataDisk(raw, for: vm))
        session.dataDiskImport?.cancel()
        await task.value
        XCTAssertEqual(session.dataDiskTransferStatus, "Data disk import canceled.")
        var attempted = false
        await session.importDataDisk(raw, for: vm, publish: { _, _ in
            attempted = true
            return .notPublished(CocoaError(.fileWriteOutOfSpace))
        })?.value
        XCTAssertTrue(attempted)
        XCTAssertTrue(session.machineSettingsEditable)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
        XCTAssertEqual(try Data(contentsOf: f.registration(vm)), registration)
        XCTAssertEqual(try Data(contentsOf: raw), payload)
        XCTAssertNil(library.latestConfiguration(for: vm).dataDisks)
    }

    /// The helper refuses a source on another drive that its VM wrote to during the copy. On one drive it
    /// clones, so a stand-in gives the helper's answer.
    func testASourceThatChangedDuringTheCopySaysToShutDownItsVM() async throws {
        let f = try HvfRuntimeSessionStoreFixture(); defer { f.clean() }
        let vm = f.config(); f.save(vm)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: vm))
        let folder = try prepare(session, vm: vm)
        let helper = session.repoRoot.appendingPathComponent("target/release/examples/snapshot_pair_cli")
        let sentence = "The source disk changed during the import, so shut down its VM and try again."
        try Data("#!/bin/sh\necho '\(sentence)' >&2\nexit 1\n".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        let raw = f.root.appendingPathComponent("saved.raw")
        try Data(repeating: 5, count: 1024).write(to: raw)
        await session.importDataDisk(raw, for: vm)?.value
        XCTAssertEqual(session.dataDiskTransferStatus, sentence)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
        XCTAssertNil(library.latestConfiguration(for: vm).dataDisks)
        XCTAssertTrue(session.machineSettingsEditable)
    }

    /// A crash mid-copy left a hidden folder as large as the disk in the VM, and every retry added one.
    func testAnImportRemovesAbandonedCopiesAndNothingElse() async throws {
        let f = try HvfRuntimeSessionStoreFixture(); defer { f.clean() }
        let vm = f.config(); f.save(vm)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: vm))
        let folder = try prepare(session, vm: vm), files = FileManager.default
        let prefix = ".bridgevm-import-"
        func make(_ name: String) throws -> URL {
            let work = folder.appendingPathComponent(name)
            try files.createDirectory(at: work.appendingPathComponent("selected"), withIntermediateDirectories: true)
            try Data([1]).write(to: work.appendingPathComponent("selected/disk.raw"))
            return work
        }
        let abandoned = try make(prefix + UUID().uuidString)
        // A link inside an abandoned folder goes; what it points at stays.
        let outside = f.root.appendingPathComponent("outside")
        try files.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data([2]).write(to: outside.appendingPathComponent("keep"))
        try files.createSymbolicLink(at: abandoned.appendingPathComponent("link"), withDestinationURL: outside)
        let locked = try make(prefix + UUID().uuidString)
        let holder = try WorkFolderLockProbe(locked); defer { holder.stop() }
        XCTAssertTrue(holder.locked)
        let link = prefix + UUID().uuidString, file = prefix + UUID().uuidString
        try files.createSymbolicLink(at: folder.appendingPathComponent(link), withDestinationURL: outside)
        try Data([3]).write(to: folder.appendingPathComponent(file))
        let others = [prefix + "mine", prefix + UUID().uuidString + ".old", "x" + prefix + UUID().uuidString,
                      ".bridgevm-export-" + UUID().uuidString, prefix + UUID().uuidString.lowercased()]
        for name in others { _ = try make(name) }
        let raw = f.root.appendingPathComponent("saved.raw")
        try Data(repeating: 5, count: 1024).write(to: raw)

        await session.importDataDisk(raw, for: vm)?.value
        XCTAssertEqual(library.latestConfiguration(for: vm).dataDisks, ["data-1.raw"], session.dataDiskTransferStatus ?? "")
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path).sorted(),
                       (others + [link, file, locked.lastPathComponent, "data-1.raw"]).sorted())
        XCTAssertEqual(try Data(contentsOf: outside.appendingPathComponent("keep")), Data([2]))
    }

    func testAFolderThatCannotBeRemovedDoesNotStopTheImport() async throws {
        let f = try HvfRuntimeSessionStoreFixture(); defer { f.clean() }
        let vm = f.config(); f.save(vm)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: vm))
        let folder = try prepare(session, vm: vm)
        let work = folder.appendingPathComponent(".bridgevm-import-" + UUID().uuidString), kept = work.appendingPathComponent("disk.raw")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try Data([1]).write(to: kept)
        XCTAssertEqual(chflags(kept.path, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = chflags(kept.path, 0) }
        let raw = f.root.appendingPathComponent("saved.raw")
        try Data(repeating: 5, count: 1024).write(to: raw)
        await session.importDataDisk(raw, for: vm)?.value
        XCTAssertEqual(library.latestConfiguration(for: vm).dataDisks, ["data-1.raw"], session.dataDiskTransferStatus ?? "")
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path))
    }

    func testAStartRemovesAnAbandonedImportButNotARunningOne() async throws {
        let f = try HvfGUIStartFixture()
        let bundle = f.root.appendingPathComponent("library/vm/bundle.vmbridge"), files = FileManager.default
        let folder = bundle.appendingPathComponent("disks")
        let abandoned = folder.appendingPathComponent(".bridgevm-import-" + UUID().uuidString)
        let running = folder.appendingPathComponent(".bridgevm-import-" + UUID().uuidString)
        for work in [abandoned, running] { try files.createDirectory(at: work, withIntermediateDirectories: true) }
        let holder = try WorkFolderLockProbe(running); defer { holder.stop() }
        XCTAssertTrue(holder.locked)
        var config = f.base.config
        config.libraryContext = HvfLibraryLaunchContext(config: VMConfig(
            id: "vm", name: "VM", displayName: "VM", backendKind: "hvf-engine", bootMode: "windows-hvf",
            bundlePath: bundle.path, runnerPath: "", launchSpecPath: "", handoffPath: "", sshKeyPath: "", sshUser: "",
            leasesPath: "", guestName: "Windows", displayWidth: 1280, displayHeight: 800, installPending: false,
            memMiB: 6144, cpuCount: 4, experimental3DAllowed: false), rootURL: f.root)
        var launched = false
        _ = await HvfGUIStartWorker.run(.init(config: config, repoRoot: f.root, policy: .attachOrStart,
            keyProvider: f.effects, processIsRunning: { _ in false },
            launch: { _ in launched = true; throw CocoaError(.executableNotLoadable) },
            effectAdmission: .init(), permit: { true }))
        XCTAssertTrue(launched)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path), [running.lastPathComponent])
        await f.clean()
    }
}
