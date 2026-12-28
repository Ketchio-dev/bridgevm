import XCTest
@testable import BridgeVMControl

final class LibraryDiskUsageTests: XCTestCase {
    private func makeVM() throws -> VMConfig {
        let bundle = LibraryDeletionTestDirectory.temporary.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("disks"), withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: bundle) }
        return VMConfig(name: "Work", displayName: "Work", backendKind: "hvf-engine", bundlePath: bundle.path,
            runnerPath: "", launchSpecPath: "", handoffPath: "", sshKeyPath: "", sshUser: "", leasesPath: "",
            guestName: "work", displayWidth: 1280, displayHeight: 800)
    }

    func testSparseSystemDiskReportsCapacityAndOnlyItsAllocatedBlocks() throws {
        var vm = try makeVM()
        vm.dataDisks = ["data-1.raw"]
        let folder = URL(fileURLWithPath: vm.bundlePath).appendingPathComponent("disks")
        try Data(count: 1 << 20).write(to: folder.appendingPathComponent("data-1.raw"))
        let disk = folder.appendingPathComponent("hvf-target.raw")
        try Data().write(to: disk)
        let handle = try FileHandle(forWritingTo: disk)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 2 << 30)
        XCTAssertEqual(LibraryDiskUsage.read(vm)?.allocated, 0)
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Data(repeating: 1, count: 4096))
        try handle.synchronize()
        let usage = try XCTUnwrap(LibraryDiskUsage.read(vm))
        XCTAssertEqual(usage.capacity, 2 << 30)
        XCTAssertEqual(LibraryDiskUsage.sizeText(usage.capacity), "2 GiB")
        XCTAssertGreaterThan(usage.allocated, 0)
        XCTAssertLessThan(usage.allocated, usage.capacity)
        let allocation = try disk.resourceValues(forKeys: [.fileAllocatedSizeKey]).fileAllocatedSize
        XCTAssertEqual(usage.allocated, UInt64(try XCTUnwrap(allocation)))
    }

    @MainActor
    func testDataDiskSummaryCountsOnlyRegisteredDisksAndHidesPartialCapacity() throws {
        var vm = try makeVM()
        let first = HvfDataDisks.url("data-1.raw", bundlePath: vm.bundlePath)
        let other = HvfDataDisks.url("data-7.raw", bundlePath: vm.bundlePath)
        try Data(count: 1 << 20).write(to: first)
        try Data(count: 2 << 20).write(to: other)
        XCTAssertNil(LibraryDiskUsage.readDataDisks(vm))

        vm.dataDisks = ["data-1.raw", "data-1.raw", "../other.raw"]
        XCTAssertEqual(LibraryDiskUsage.readDataDisks(vm)?.summary, "1 data disk · 1 MiB total capacity")
        vm.dataDisks = ["data-1.raw", "data-7.raw"]
        let complete = try XCTUnwrap(LibraryDiskUsage.readDataDisks(vm))
        XCTAssertEqual(complete.summary, "2 data disks · 3 MiB total capacity")
        XCTAssertNil(complete.warning)

        try FileManager.default.removeItem(at: other)
        let partial = try XCTUnwrap(LibraryDiskUsage.readDataDisks(vm))
        XCTAssertNil(partial.capacity)
        XCTAssertEqual(partial.summary, "2 data disks · 1 unavailable")
        XCTAssertEqual(partial.warning, "Data disk 7 is unavailable. Check Settings › Disk.")
        try FileManager.default.createSymbolicLink(at: other, withDestinationURL: first)
        XCTAssertEqual(LibraryDiskUsage.readDataDisks(vm)?.unavailable, ["data-7.raw"])
        try Data([42]).write(to: first)
        XCTAssertEqual(LibraryDiskUsage.readDataDisks(vm)?.unavailable, ["data-1.raw", "data-7.raw"])
    }

    func testDataDiskAliasesCannotCountTheSameFileTwice() throws {
        var vm = try makeVM()
        let fm = FileManager.default
        let disk = URL(fileURLWithPath: vm.bundlePath).appendingPathComponent("disks/hvf-target.raw")
        let first = HvfDataDisks.url("data-1.raw", bundlePath: vm.bundlePath)
        let other = HvfDataDisks.url("data-2.raw", bundlePath: vm.bundlePath)
        try Data(count: 1024).write(to: disk)
        try Data(count: 1024).write(to: first)
        vm.dataDisks = ["data-2.raw", "data-1.raw"]
        try fm.linkItem(at: first, to: other)
        let duplicate = try XCTUnwrap(LibraryDiskUsage.readDataDisks(vm))
        XCTAssertEqual(duplicate.unavailable, ["data-1.raw"], "the first registered disk owns the file")
        XCTAssertNil(duplicate.capacity)
        try fm.removeItem(at: other)
        try fm.linkItem(at: disk, to: other)
        XCTAssertEqual(LibraryDiskUsage.readDataDisks(vm)?.unavailable, ["data-2.raw"])
        try fm.removeItem(at: other)
        try fm.copyItem(at: first, to: other)
        XCTAssertEqual(LibraryDiskUsage.readDataDisks(vm)?.capacity, 2048, "independent copies count separately")
    }

    func testUnavailableExplicitDiskNeverFallsBackToDefaultOrPreviousMeasurement() throws {
        var vm = try makeVM()
        let bundle = URL(fileURLWithPath: vm.bundlePath)
        try Data(count: 512).write(to: bundle.appendingPathComponent("disks/hvf-target.raw"))
        let disk = bundle.appendingPathComponent("custom.raw")
        vm.diskPath = disk.path
        XCTAssertNil(LibraryDiskUsage.read(vm))
        try Data(count: 8192).write(to: disk)
        XCTAssertEqual(LibraryDiskUsage.read(vm)?.capacity, 8192)
        try FileManager.default.removeItem(at: disk)
        XCTAssertNil(LibraryDiskUsage.read(vm))
        try FileManager.default.createDirectory(at: disk, withIntermediateDirectories: false)
        XCTAssertNil(LibraryDiskUsage.read(vm))
    }

    func testAliasedPathsMeasureTheRestoredDiskInsteadOfItsPlaceholder() throws {
        let saved = try makeVM()
        let fm = FileManager.default
        let bundle = URL(fileURLWithPath: saved.bundlePath)
        let disk = bundle.appendingPathComponent("disks/hvf-target.raw")
        try Data(count: 32768).write(to: disk)
        let links = bundle.appendingPathComponent("links")
        try fm.createDirectory(at: links, withIntermediateDirectories: false)
        let ancestor = links.appendingPathComponent("library")
        try fm.createSymbolicLink(at: ancestor, withDestinationURL: bundle.deletingLastPathComponent())
        let alias = links.appendingPathComponent("selected.raw")
        try fm.createSymbolicLink(at: alias, withDestinationURL: disk)

        // The bundle is saved through a linked folder, or the disk through a link; both start and can be duplicated.
        var throughAncestor = saved
        throughAncestor.bundlePath = ancestor.appendingPathComponent(bundle.lastPathComponent).path
        throughAncestor.diskPath = disk.path
        var throughAlias = saved
        throughAlias.diskPath = alias.path
        let configs = [("ancestor", throughAncestor), ("alias", throughAlias)]
        for (name, vm) in configs { XCTAssertEqual(LibraryDiskUsage.read(vm)?.capacity, 32768, name) }

        let current = disk.deletingLastPathComponent().appendingPathComponent(LibraryDiskUsage.managedPairName + "/current")
        try fm.createDirectory(at: current, withIntermediateDirectories: true)
        try Data(count: 16384).write(to: current.appendingPathComponent("disk.raw"))
        for (name, vm) in configs { XCTAssertEqual(LibraryDiskUsage.read(vm)?.capacity, 16384, name) }
        try fm.removeItem(at: current.appendingPathComponent("disk.raw"))
        for (name, vm) in configs { XCTAssertNil(LibraryDiskUsage.read(vm), name) }
    }

    func testRestoreMeasuresSelectedDiskAndNeverFallsBackToPlaceholderWhenCurrentIsMissing() throws {
        let vm = try makeVM()
        let folder = URL(fileURLWithPath: vm.bundlePath).appendingPathComponent("disks")
        let bundle = URL(fileURLWithPath: vm.bundlePath)
        let disk = folder.appendingPathComponent("hvf-target.raw")
        let vars = bundle.appendingPathComponent("metadata/hvf-vars.fd")
        try FileManager.default.createDirectory(at: vars.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: 16384).write(to: disk)
        try Data(count: 512).write(to: vars)
        let snapshot = bundle.appendingPathComponent("saved.snapshot")
        let helper = HvfMediaImportTestSupport.helper
        _ = try HvfWindowsSnapshotCommand.invoke(helper, ["create", disk.path, vars.path, snapshot.path, "work"])
        try Data(count: 32768).write(to: disk)
        _ = try HvfWindowsSnapshotCommand.invoke(helper, ["restore", snapshot.path, disk.path, vars.path])
        let pair = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: folder.path)
            .first { $0.hasPrefix(".bridgevm-pair-") })
        let selected = folder.appendingPathComponent(pair + "/current/disk.raw")
        XCTAssertEqual(try disk.resourceValues(forKeys: [.fileSizeKey]).fileSize, 32768)
        XCTAssertEqual(LibraryDiskUsage.read(vm)?.capacity, 16384)
        try FileManager.default.removeItem(at: selected)
        XCTAssertNil(LibraryDiskUsage.read(vm))
    }
}
