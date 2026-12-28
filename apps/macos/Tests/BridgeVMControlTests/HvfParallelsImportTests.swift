import SwiftUI
import XCTest
@testable import BridgeVMControl

/// A Parallels disk is a folder, so every step that expects a file has to know it.
@MainActor
final class HvfParallelsImportTests: XCTestCase {
    private static let guid = "{5fbaabe3-6958-40ff-92a7-860e329aab41}"
    private static let none = "{00000000-0000-0000-0000-000000000000}"

    /// `name` in `parent`: a 2 MiB disk in two plain halves, and the RAW bytes it holds.
    private func makeDisk(_ name: String, in parent: URL) throws -> (folder: URL, raw: Data) {
        let folder = parent.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let halves = [Data(repeating: 0x41, count: 1 << 20), Data(repeating: 0x42, count: 1 << 20)]
        var storages = ""
        for (index, half) in halves.enumerated() {
            try half.write(to: folder.appendingPathComponent("\(name).\(index).hds"))
            storages += "<Storage><Start>\(index * 2048)</Start><End>\((index + 1) * 2048)</End><Image>"
                + "<GUID>\(Self.guid)</GUID><Type>Plain</Type><File>\(name).\(index).hds</File></Image></Storage>"
        }
        try Data("""
        <Parallels_disk_image Version="1.0"><Disk_Parameters><Disk_size>4096</Disk_size></Disk_Parameters>\
        <StorageData>\(storages)</StorageData><Snapshots><Shot><GUID>\(Self.guid)</GUID>\
        <ParentGUID>\(Self.none)</ParentGUID></Shot></Snapshots></Parallels_disk_image>
        """.utf8).write(to: folder.appendingPathComponent("DiskDescriptor.xml"))
        try Data().write(to: folder.appendingPathComponent(name)) // Parallels keeps an empty file of this name
        return (folder, halves[0] + halves[1])
    }

    func testEveryLevelOfAParallelsVMImportsItsDisk() throws {
        let fixture = try FirstRunImportTransactionFixture()
        defer { fixture.remove() }
        let vm = fixture.root.appendingPathComponent("Windows 11.pvm", isDirectory: true)
        let (disk, raw) = try makeDisk("harddisk.hdd", in: vm)
        for picked in [vm, disk, disk.appendingPathComponent("harddisk.hdd"),
                       disk.appendingPathComponent("harddisk.hdd.1.hds")] {
            XCTAssertEqual(HvfImportedDiskFormat.detect(path: picked.path), .parallels, picked.path)
            XCTAssertNil(VMLibrary.windowsHVFImportError(targetDiskPath: picked.path, varsPath: ""), picked.path)
            var percents: [Int] = []
            let copied = fixture.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: copied, withIntermediateDirectories: false)
            let target = copied.appendingPathComponent("disk.raw")
            try HvfMediaImport.copy(disk: picked.path, vars: fixture.vars.path, toDisk: target,
                toVars: copied.appendingPathComponent("vars.fd"), helper: HvfMediaImportTestSupport.helper,
                converting: { format, percent in XCTAssertEqual(format, .parallels); percents.append(percent) })
            XCTAssertEqual(try Data(contentsOf: target), raw, picked.path)
            XCTAssertEqual(percents.last, 100)
        }

        var inputs = fixture.inputs()
        inputs.diskPath = vm.path
        guard case .committed(let config) = FirstRunImportWorker.run(inputs, libraryRoot: fixture.library,
            snapshotHelper: HvfMediaImportTestSupport.helper) else { return XCTFail("a Parallels VM must import") }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(config.diskPath))), raw)
    }

    func testAParallelsDiskCanBeDroppedWhereAFolderCannot() throws {
        let fixture = try FirstRunImportTransactionFixture()
        defer { fixture.remove() }
        let vm = fixture.root.appendingPathComponent("Windows 11.pvm", isDirectory: true)
        let (disk, _) = try makeDisk("harddisk.hdd", in: vm)
        var path = ""
        let binding = Binding(get: { path }, set: { path = $0 })
        for dropped in [vm, disk] {
            XCTAssertEqual(NewVMDraft.Kind.importDisk.droppedFile([dropped]), dropped)
            XCTAssertNil(NewVMDraft.Kind.installWindows.droppedFile([dropped]))
            XCTAssertTrue(LibraryFileField.selectDrop([dropped], directory: false, parallelsDisk: true, path: binding))
            XCTAssertEqual(path, dropped.path)
            XCTAssertFalse(LibraryFileField.selectDrop([dropped], directory: false, path: binding), "other file fields")
        }
        XCTAssertFalse(LibraryFileField.selectDrop([fixture.root], directory: false, parallelsDisk: true, path: binding))
        XCTAssertNil(NewVMDraft.Kind.importDisk.droppedFile([fixture.root]))
        XCTAssertNotNil(VMLibrary.windowsHVFImportError(targetDiskPath: fixture.root.path, varsPath: ""))
    }

    func testAVMWithSeveralDisksAsksWhichOne() throws {
        let fixture = try FirstRunImportTransactionFixture()
        defer { fixture.remove() }
        let vm = fixture.root.appendingPathComponent("Windows 11.pvm", isDirectory: true)
        let (first, _) = try makeDisk("harddisk1.hdd", in: vm)
        // The empty namesake file inside a disk is not itself a disk folder.
        try Data().write(to: vm.appendingPathComponent("empty.hdd"))
        XCTAssertNotNil(HvfParallelsDisk.folder(at: vm.path))
        let (second, _) = try makeDisk("harddisk2.hdd", in: vm)
        XCTAssertEqual(NewVMDraft.Kind.importDisk.droppedFile([vm]), vm, "the form then says what to choose")
        XCTAssertEqual(VMLibrary.windowsHVFImportError(targetDiskPath: vm.path, varsPath: ""), HvfParallelsDisk.severalDisks)
        XCTAssertNil(VMLibrary.windowsHVFImportError(targetDiskPath: first.path, varsPath: ""))

        // Losing the drive that holds Windows must not silently select the remaining data disk.
        try FileManager.default.removeItem(at: second)
        try FileManager.default.createSymbolicLink(at: second, withDestinationURL: fixture.root.appendingPathComponent("Offline.hdd"))
        XCTAssertNil(HvfParallelsDisk.folder(at: vm.path))
        XCTAssertEqual(VMLibrary.windowsHVFImportError(targetDiskPath: vm.path, varsPath: ""), HvfParallelsDisk.severalDisks)
        XCTAssertNil(VMLibrary.windowsHVFImportError(targetDiskPath: first.path, varsPath: ""))
    }

    func testImportCannotCheckForOpenFilesInAnUnreadableDiskFolder() throws {
        let fixture = try FirstRunImportTransactionFixture()
        defer { fixture.remove() }
        let (disk, _) = try makeDisk("harddisk.hdd", in: fixture.root)
        let fm = FileManager.default
        try fm.setAttributes([.posixPermissions: 0o300], ofItemAtPath: disk.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: disk.path) }
        try XCTSkipIf(fm.isReadableFile(atPath: disk.path), "This user can still list the folder")
        let target = fixture.root.appendingPathComponent("result.raw")
        XCTAssertThrowsError(try HvfMediaImport.copy(disk: disk.path, vars: fixture.vars.path, toDisk: target,
            toVars: fixture.root.appendingPathComponent("result.fd"), helper: HvfMediaImportTestSupport.helper))
        XCTAssertFalse(fm.fileExists(atPath: target.path))
    }

    /// Runs `body` while another process has `file` open for writing, as a running VM does.
    private func whileOpenElsewhere<T>(_ file: URL, _ body: () throws -> T) throws -> T {
        _ = HvfMediaImportTestSupport.helper // A cold build can outlast the holder.
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/bin/sh")
        holder.arguments = ["-c", "exec 3<>\"$0\"; exec sleep 30", file.path]
        try holder.run()
        defer { holder.terminate(); holder.waitUntilExit() }
        let deadline = Date().addingTimeInterval(5)
        while !HvfMediaSourceHolder.othersHaveOpen(file.path), Date() < deadline { usleep(20_000) }
        XCTAssertTrue(HvfMediaSourceHolder.othersHaveOpen(file.path))
        return try body()
    }

    func testADiskLinkedIntoAVMIsRefusedWhileInUseAndThenImports() throws {
        let fixture = try FirstRunImportTransactionFixture()
        defer { fixture.remove() }
        let (disk, raw) = try makeDisk("harddisk.hdd", in: fixture.root.appendingPathComponent("Other drive"))
        let vm = fixture.root.appendingPathComponent("Windows 11.pvm", isDirectory: true)
        try FileManager.default.createDirectory(at: vm, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: vm.appendingPathComponent("harddisk.hdd"), withDestinationURL: disk)
        let folder = try XCTUnwrap(HvfParallelsDisk.folder(at: vm.path))
        XCTAssertEqual(try HvfParallelsDisk.files(in: folder).count, 4, "the descriptor, two halves and the empty file")

        var inputs = fixture.inputs()
        inputs.diskPath = vm.path
        let held = try whileOpenElsewhere(disk.appendingPathComponent("harddisk.hdd.1.hds")) {
            FirstRunImportWorker.run(inputs, libraryRoot: fixture.library, snapshotHelper: HvfMediaImportTestSupport.helper)
        }
        guard case .failed(let running) = held else { return XCTFail("a disk in use must be refused: \(held)") }
        XCTAssertEqual(running, "Shut down the VM that uses this disk, then import again.")
        guard case .committed(let config) = FirstRunImportWorker.run(inputs, libraryRoot: fixture.library,
            snapshotHelper: HvfMediaImportTestSupport.helper) else { return XCTFail("a linked disk must import") }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(config.diskPath))), raw)
    }

    func testARunningOrRefusedParallelsDiskSaysWhatToDo() throws {
        let fixture = try FirstRunImportTransactionFixture()
        defer { fixture.remove() }
        let (disk, _) = try makeDisk("harddisk.hdd", in: fixture.root)
        XCTAssertTrue(HvfImportSpace.tooLittle(disk: disk, into: fixture.root, available: { _ in 1 << 30 }))
        XCTAssertFalse(HvfImportSpace.tooLittle(disk: disk, into: fixture.root, available: { _ in 1 << 40 }))
        var inputs = fixture.inputs()
        inputs.diskPath = disk.path

        let held = try whileOpenElsewhere(disk.appendingPathComponent("harddisk.hdd.1.hds")) {
            FirstRunImportWorker.run(inputs, libraryRoot: fixture.library, snapshotHelper: HvfMediaImportTestSupport.helper)
        }
        guard case .failed(let running) = held else { return XCTFail("a disk in use must be refused: \(held)") }
        XCTAssertEqual(running, "Shut down the VM that uses this disk, then import again.")

        let descriptor = disk.appendingPathComponent("DiskDescriptor.xml")
        let xml = try String(contentsOf: descriptor, encoding: .utf8)
        for (from, to, sentence) in [
            ("</Disk_size>", "</Disk_size><Encryption><Engine>{4fe8e0f4}</Engine></Encryption>",
             "This Parallels disk is encrypted. Turn off encryption for the VM in Parallels Desktop and import it again."),
            ("<File>harddisk", "<File>../harddisk",
             "This Parallels disk keeps part of its data in another folder. Make a full clone of the VM in Parallels Desktop and import the clone."),
        ] {
            try Data(xml.replacingOccurrences(of: from, with: to).utf8).write(to: descriptor)
            let result = FirstRunImportWorker.run(inputs, libraryRoot: fixture.library,
                                                  snapshotHelper: HvfMediaImportTestSupport.helper)
            guard case .failed(let message) = result else { return XCTFail("must be refused: \(result)") }
            XCTAssertEqual(message, sentence)
        }
        XCTAssertTrue(VMLibrary.list(rootURL: fixture.library).isEmpty)
    }
}
