import XCTest
@testable import BridgeVMControl

final class FirstRunImportDiskFormatTests: XCTestCase {
    private final class Stages: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [FirstRunImportStage] = []
        func append(_ stage: FirstRunImportStage) { lock.lock(); values.append(stage); lock.unlock() }
        var snapshot: [FirstRunImportStage] { lock.lock(); defer { lock.unlock() }; return values }
    }

    func testQCOW2IsConvertedToTheRawDiskItDescribes() throws {
        let fixture = try FirstRunImportTransactionFixture()
        defer { fixture.remove() }
        let (image, raw) = HvfQCOW2TestImage.make()
        try image.write(to: fixture.disk)
        // Some VM apps keep efi_vars.fd beside the disk as a link; a linked vars path must still give an independent copy.
        let linkedVars = fixture.root.appendingPathComponent("efi_vars.fd")
        try FileManager.default.createSymbolicLink(at: linkedVars, withDestinationURL: fixture.vars)
        XCTAssertEqual(chflags(fixture.vars.path, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = chflags(fixture.vars.path, 0) }
        let sourceMode = try FileManager.default.attributesOfItem(atPath: fixture.vars.path)[.posixPermissions] as? NSNumber
        var inputs = fixture.inputs()
        inputs.varsPath = linkedVars.path
        let stages = Stages()

        let result = FirstRunImportWorker.run(inputs, libraryRoot: fixture.library,
            snapshotHelper: HvfMediaImportTestSupport.helper, progress: { stages.append($0) })

        guard case .committed(let config) = result else { return XCTFail("a QCOW2 disk must import: \(result)") }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(config.diskPath))), raw)
        let layout = FirstRunImport.BundleLayout(bundleURL: URL(fileURLWithPath: config.bundlePath))
        XCTAssertEqual(try Data(contentsOf: layout.varsURL), try Data(contentsOf: fixture.vars))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: layout.varsURL.path)[.type] as? FileAttributeType,
                       .typeRegular)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: fixture.vars.path)[.posixPermissions] as? NSNumber,
                       sourceMode)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: fixture.vars.path)[.immutable] as? Bool, true)
        XCTAssertTrue(FileManager.default.isWritableFile(atPath: layout.varsURL.path))
        let mode = try FileManager.default.attributesOfItem(atPath: XCTUnwrap(config.diskPath))[.posixPermissions]
        XCTAssertEqual((mode as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try Data(contentsOf: fixture.disk), image, "the source is not modified")
        let seen = stages.snapshot
        XCTAssertEqual(seen.first, .validating)
        XCTAssertEqual(seen.dropFirst().first, .converting(.qcow2, percent: 0))
        XCTAssertTrue(seen.contains(.converting(.qcow2, percent: 100)), "\(seen)")
        XCTAssertEqual(seen.last, .saving)
        XCTAssertEqual(FirstRunImportStage.converting(.qcow2, percent: 0).label, "Converting QCOW2 disk…")
        XCTAssertEqual(FirstRunImportStage.converting(.vhdx, percent: 42).label, "Converting VHDX disk… 42%")
    }

    func testReplacingUEFIVariablesDuringConversionDoesNotPublishAMixedPair() throws {
        let fixture = try FirstRunImportTransactionFixture()
        defer { fixture.remove() }
        try HvfQCOW2TestImage.make().image.write(to: fixture.disk)
        let replacement = fixture.root.appendingPathComponent("replacement.fd")
        try FileManager.default.copyItem(at: fixture.vars, to: replacement)
        let writer = try FileHandle(forWritingTo: replacement)
        try writer.write(contentsOf: Data([9]))
        try writer.close()
        let result = FirstRunImportWorker.run(fixture.inputs(), libraryRoot: fixture.library,
            snapshotHelper: HvfMediaImportTestSupport.helper, progress: { stage in
                if stage == .converting(.qcow2, percent: 100), FileManager.default.fileExists(atPath: replacement.path) {
                    XCTAssertEqual(rename(replacement.path, fixture.vars.path), 0)
                }
            })
        XCTAssertFalse(FileManager.default.fileExists(atPath: replacement.path))
        guard case .failed(let message) = result else { return XCTFail("registered mismatched disk and boot settings") }
        XCTAssertTrue(message.contains("UEFI variables"), message)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.entry.path))
        guard case .committed = FirstRunImportWorker.run(fixture.inputs(), libraryRoot: fixture.library,
            snapshotHelper: HvfMediaImportTestSupport.helper) else { return XCTFail("stable pair must import on retry") }
    }

    func testClassicVHDFooterIsRecognizedIndependentlyOfPathExtension() throws {
        let fixture = try FirstRunImportTransactionFixture()
        defer { fixture.remove() }
        let disk = fixture.root.appendingPathComponent("installed.vhd")
        let raw = Data(repeating: 0x42, count: 4096)
        try raw.write(to: disk)
        XCTAssertNil(HvfImportedDiskFormat.detect(path: disk.path))

        var footer = Data(count: 512)
        footer.replaceSubrange(0..<8, with: "conectix".utf8)
        footer.replaceSubrange(12..<16, with: [0, 1, 0, 0])
        footer[63] = 2
        try (raw + footer).write(to: fixture.disk)
        XCTAssertEqual(HvfImportedDiskFormat.detect(path: fixture.disk.path), .vhd)
    }

    func testDynamicVHDMissingItsTrailingFooterIsNotCopiedAsRaw() throws {
        // A dynamic VHD carries another footer at byte zero, even if a copy was interrupted.
        var image = Data(count: 4096)
        image.replaceSubrange(0..<8, with: "conectix".utf8)
        image.replaceSubrange(12..<16, with: [0, 1, 0, 0])
        image[22] = 2 // dynamic header at 512
        image[63] = 3
        image.replaceSubrange(512..<520, with: "cxsparse".utf8)
        try assertRefused(image, sentence: "The disk image is damaged.")
    }

    func testABackingFileIsRefusedWithTheConvertersSentence() throws {
        try assertRefused(HvfQCOW2TestImage.make(backingFile: true).image,
                          sentence: "This disk depends on a backing file. Export a standalone disk from the original VM app and import the copy.")
    }

    func testDamagedQCOW2AndVHDXHeadersAreRefusedByTheConverter() throws {
        for (header, sentence) in [(Data([0x51, 0x46, 0x49, 0xfb]), "This disk uses an unsupported feature. Export it as RAW from the original VM app and import the copy."),
                                   (Data("vhdxfile".utf8), "The disk image is damaged.")] {
            var sourceDisk = header
            sourceDisk.count = 4096
            try assertRefused(sourceDisk, sentence: sentence)
        }
    }

    func testRawContentWithContainerExtensionStillImports() throws {
        let fixture = try FirstRunImportTransactionFixture()
        defer { fixture.remove() }
        let disk = fixture.root.appendingPathComponent("installed.qcow2")
        try FileManager.default.moveItem(at: fixture.disk, to: disk)
        var inputs = fixture.inputs()
        inputs.diskPath = disk.path

        let result = FirstRunImportWorker.run(inputs, libraryRoot: fixture.library,
            snapshotHelper: HvfMediaImportTestSupport.helper)
        guard case .committed(let config) = result else {
            return XCTFail("Raw content remains importable regardless of the filename extension")
        }
        XCTAssertEqual(VMLibrary.list(rootURL: fixture.library).map(\.id), [config.id])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(config.diskPath))),
            try Data(contentsOf: disk))
        try FileManager.default.moveItem(at: disk, to: fixture.disk)
        try fixture.assertPersisted()
    }

    func testOnlySparseVMDKVersionOneReachesTheConverter() throws {
        let fixture = try FirstRunImportTransactionFixture()
        defer { fixture.remove() }
        let magic = Data("KDMV".utf8)
        try (magic + Data([1, 0, 0, 0])).write(to: fixture.disk)
        XCTAssertEqual(HvfImportedDiskFormat.detect(path: fixture.disk.path), .vmdk)
        XCTAssertNil(FirstRunImport.validate(fixture.inputs()))
        XCTAssertEqual(FirstRunImportStage.converting(.vmdk, percent: 42).label, "Converting VMDK disk… 42%")

        // Other versions and text descriptors used to be taken for tiny RAW disks.
        for header in [magic, magic + Data([2, 0, 0, 0]), magic + Data([3, 0, 0, 0]),
                       Data("# Disk DescriptorFile\nversion=1\n".utf8)] {
            try header.write(to: fixture.disk)
            let message = try XCTUnwrap(FirstRunImport.validate(fixture.inputs()), "VMDK was taken for a RAW disk")
            XCTAssertEqual(message.description, "To import a VMDK disk, convert it to RAW, QCOW2, VDI, VHD, or VHDX, for example with qemu-img convert -O qcow2 in Terminal, then choose the converted file.")
        }
    }

    func testStandaloneVDIDynamicVHDAndSparseVMDKConvertToRaw() throws {
        let qemuImg = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
            .map { URL(fileURLWithPath: String($0)).appendingPathComponent("qemu-img") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
        guard let qemuImg else { throw XCTSkip("qemu-img creates the disk fixtures") }
        let formats: [(String, HvfImportedDiskFormat)] = [("vdi", .vdi), ("vpc", .nonFixedVHD), ("vmdk", .vmdk)]
        for (format, expected) in formats {
            let fixture = try FirstRunImportTransactionFixture()
            defer { fixture.remove() }
            let raw = Data(repeating: 0x42, count: 1_048_576)
            try raw.write(to: fixture.disk)
            let image = fixture.root.appendingPathComponent("export.raw")
            let converter = Process()
            converter.executableURL = qemuImg
            let options = format == "vpc" ? ["-o", "subformat=dynamic,force_size=on"] : []
            converter.arguments = ["convert", "-f", "raw", "-O", format] + options + [fixture.disk.path, image.path]
            try converter.run()
            converter.waitUntilExit()
            XCTAssertEqual(converter.terminationStatus, 0)
            let source = try Data(contentsOf: image)
            var inputs = fixture.inputs()
            inputs.diskPath = image.path
            let stages = Stages()
            let result = FirstRunImportWorker.run(inputs, libraryRoot: fixture.library,
                snapshotHelper: HvfMediaImportTestSupport.helper, progress: { stages.append($0) })
            guard case let .committed(config) = result else { return XCTFail("\(format): \(result)") }
            let copied = URL(fileURLWithPath: try XCTUnwrap(config.diskPath))
            XCTAssertEqual(try Data(contentsOf: copied), raw, format)
            XCTAssertEqual(try Data(contentsOf: image), source, "the source is not modified")
            XCTAssertTrue(stages.snapshot.contains(.converting(expected, percent: 100)), "\(stages.snapshot)")
        }
    }

    /// Its VM was started in the other app during the import: the new VM got a mix of old and new blocks and
    /// was reported as ready. Writes come from this process, which the check for other apps leaves out.
    func testAParallelsDiskWrittenDuringTheImportIsRefused() throws {
        let fixture = try FirstRunImportTransactionFixture()
        defer { fixture.remove() }
        let guid = "{5fbaabe3-6958-40ff-92a7-860e329aab41}", none = "{00000000-0000-0000-0000-000000000000}"
        let disk = fixture.root.appendingPathComponent("harddisk.hdd", isDirectory: true)
        try FileManager.default.createDirectory(at: disk, withIntermediateDirectories: false)
        var storages = ""
        for index in 0..<2 {
            try Data(repeating: 0x41, count: 32 << 20).write(to: disk.appendingPathComponent("\(index).hds"))
            storages += "<Storage><Start>\(index * 65536)</Start><End>\((index + 1) * 65536)</End><Image>"
                + "<GUID>\(guid)</GUID><Type>Plain</Type><File>\(index).hds</File></Image></Storage>"
        }
        try Data("""
        <Disk_Parameters><Disk_size>131072</Disk_size></Disk_Parameters><StorageData>\(storages)</StorageData>\
        <Snapshots><Shot><GUID>\(guid)</GUID><ParentGUID>\(none)</ParentGUID></Shot></Snapshots>
        """.utf8).write(to: disk.appendingPathComponent("DiskDescriptor.xml"))
        var inputs = fixture.inputs()
        inputs.diskPath = disk.path

        let second = open(disk.appendingPathComponent("1.hds").path, O_WRONLY)
        XCTAssertGreaterThanOrEqual(second, 0)
        let running = NSLock(), stopped = DispatchSemaphore(value: 0)
        running.lock()
        Thread.detachNewThread {
            var byte: UInt8 = 0
            while !running.try() { byte &+= 1; pwrite(second, &byte, 1, 0); usleep(200) }
            stopped.signal()
        }
        let result = FirstRunImportWorker.run(inputs, libraryRoot: fixture.library,
                                              snapshotHelper: HvfMediaImportTestSupport.helper)
        running.unlock()
        stopped.wait()
        close(second)
        guard case .failed(let message) = result else { return XCTFail("a changing disk must be refused: \(result)") }
        XCTAssertEqual(message, "The source disk changed during the import, so shut down its VM and try again.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.entry.path))
        guard case .committed = FirstRunImportWorker.run(inputs, libraryRoot: fixture.library,
            snapshotHelper: HvfMediaImportTestSupport.helper) else { return XCTFail("the same disk must import once its VM is off") }
    }

    private func assertRefused(
        _ sourceDisk: Data, sentence: String, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let fixture = try FirstRunImportTransactionFixture()
        defer { fixture.remove() }
        try sourceDisk.write(to: fixture.disk)
        let sourceVars = try Data(contentsOf: fixture.vars)

        let result = FirstRunImportWorker.run(fixture.inputs(), libraryRoot: fixture.library,
            snapshotHelper: HvfMediaImportTestSupport.helper)
        if case .failed(let message) = result {
            XCTAssertTrue(message.contains(sentence), message, file: file, line: line)
            XCTAssertFalse(message.contains("progress"), message, file: file, line: line)
        } else {
            XCTFail("the converter's refusal must stop the import", file: file, line: line)
        }
        XCTAssertTrue(VMLibrary.list(rootURL: fixture.library).isEmpty, file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.entry.path), file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: fixture.disk), sourceDisk, file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: fixture.vars), sourceVars, file: file, line: line)
    }
}
