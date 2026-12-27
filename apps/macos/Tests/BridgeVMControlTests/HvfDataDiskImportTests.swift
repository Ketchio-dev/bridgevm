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
        let copy = folder.appendingPathComponent("data-3.raw")
        XCTAssertEqual(library.latestConfiguration(for: vm).dataDisks, ["data-1.raw", "data-3.raw"], session.dataDiskTransferStatus ?? "")
        XCTAssertEqual(session.config.dataDisks, [first.path, copy.path])
        XCTAssertEqual(try Data(contentsOf: copy), payload)
        try Data([9]).write(to: copy)
        XCTAssertEqual(try Data(contentsOf: stray), Data([7]))
        XCTAssertEqual(try Data(contentsOf: first), payload)
        XCTAssertEqual(try Data(contentsOf: backup), payload)
        XCTAssertNil(session.importDataDisk(backup, for: vm), "An old picker cannot overwrite the new disk list")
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
}
