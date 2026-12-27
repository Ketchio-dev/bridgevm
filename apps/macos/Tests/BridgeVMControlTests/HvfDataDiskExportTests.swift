import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfDataDiskExportTests: XCTestCase {
    func testExportKeepsEarlierCopiesAndDoesNotChangeTheRegistrationOrTheDisk() async throws {
        let f = try HvfRuntimeSessionStoreFixture(); defer { f.clean() }
        var vm = f.config(); vm.dataDisks = ["data-1.raw", "data-2.raw"]; f.save(vm)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: vm))
        let source = HvfDataDisks.url("data-2.raw", bundlePath: vm.bundlePath)
        let helper = session.repoRoot.appendingPathComponent("target/release/examples/snapshot_pair_cli")
        let folder = f.root.appendingPathComponent("Backups", isDirectory: true)
        let files = FileManager.default
        for directory in [source.deletingLastPathComponent(), helper.deletingLastPathComponent(), folder] {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try files.copyItem(at: HvfMediaImportTestSupport.helper, to: helper)
        let original = Data(repeating: 7, count: 4096)
        try original.write(to: source)
        let registration = try Data(contentsOf: f.registration(vm))
        let id = try XCTUnwrap(HvfDataDisks.removal(at: source))
        let previous = folder.appendingPathComponent("windows-data-2.raw")
        try Data([8]).write(to: previous)
        let task = try XCTUnwrap(session.exportDataDisk("data-2.raw", identity: id, to: folder))
        XCTAssertTrue(library.vmPreparationInProgress)
        XCTAssertFalse(session.machineSettingsEditable)
        XCTAssertNotNil(library.libraryActionRefusal(for: vm))
        XCTAssertNil(session.exportDataDisk("data-2.raw", identity: id, to: folder))
        await task.value
        XCTAssertFalse(library.vmPreparationInProgress)
        XCTAssertTrue(session.machineSettingsEditable)
        XCTAssertNil(session.dataDiskExport)
        let output = folder.appendingPathComponent("windows-data-2 2.raw")
        XCTAssertTrue(session.dataDiskTransferStatus?.contains(output.lastPathComponent) == true, session.dataDiskTransferStatus ?? "")
        XCTAssertEqual(try Data(contentsOf: output), original)
        try Data([9]).write(to: output)
        XCTAssertEqual(try Data(contentsOf: previous), Data([8]))
        XCTAssertEqual(try Data(contentsOf: source), original)
        XCTAssertEqual(try Data(contentsOf: f.registration(vm)), registration)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path).count, 2)
    }

    func testCancellationReplacementAndDisconnectedOrBusyVMNeverPublish() async throws {
        let f = try HvfRuntimeSessionStoreFixture(); defer { f.clean() }
        var vm = f.config(); vm.bootMode = HvfLinuxGuest.bootMode; vm.dataDisks = ["data-1.raw"]; f.save(vm)
        let library = f.library(probe: HvfClipboardSyncProbe())
        defer { withExtendedLifetime(library) {} }
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: vm))
        let source = HvfDataDisks.url("data-1.raw", bundlePath: vm.bundlePath)
        let helper = session.repoRoot.appendingPathComponent("target/release/examples/snapshot_pair_cli")
        let folder = f.root.appendingPathComponent("Backups", isDirectory: true)
        let files = FileManager.default
        for directory in [source.deletingLastPathComponent(), helper.deletingLastPathComponent(), folder] {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try files.copyItem(at: HvfMediaImportTestSupport.helper, to: helper)
        try Data(repeating: 2, count: 512).write(to: source)
        let id = try XCTUnwrap(HvfDataDisks.removal(at: source))
        func start() -> Task<Void, Never>? { session.exportDataDisk("data-1.raw", identity: id, to: folder) }
        session.connectionState = .booting
        XCTAssertNil(start())
        session.connectionState = .stopped
        let task = try XCTUnwrap(start())
        session.dataDiskExport?.cancel()
        await task.value
        XCTAssertEqual(session.dataDiskTransferStatus, "Data disk export canceled.")
        await session.exportDataDisk("data-1.raw", identity: id, to: source.deletingLastPathComponent())?.value
        XCTAssertTrue(session.dataDiskTransferStatus?.contains("outside") == true)
        try files.moveItem(at: source, to: f.root.appendingPathComponent("original"))
        await start()?.value
        try Data(repeating: 3, count: 512).write(to: source)
        await start()?.value
        XCTAssertEqual(session.dataDiskTransferStatus, HvfDataDisks.unavailable)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path), [])
        XCTAssertEqual(try Data(contentsOf: source), Data(repeating: 3, count: 512))
        XCTAssertFalse(library.vmPreparationInProgress)
    }
}
