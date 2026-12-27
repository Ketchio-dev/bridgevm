import XCTest
@testable import BridgeVMControl

final class HvfCurrentGenerationImportTests: XCTestCase {
    private var helper: URL { HvfMediaImportTestSupport.helper }

    private struct Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hvf-current-import-" + UUID().uuidString)
        var disk: URL { root.appendingPathComponent("disk.raw") }
        var vars: URL { root.appendingPathComponent("vars.fd") }
        var snapshot: URL { root.appendingPathComponent("snapshot") }

        init() throws {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            try Data("disk-old".utf8).write(to: disk)
            try Data("vars-old".utf8).write(to: vars)
            let handle = try FileHandle(forWritingTo: vars)
            try handle.truncate(atOffset: VMLibrary.windowsHVFVarsBytes)
            try handle.close()
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
        func inputs(_ name: String) -> FirstRunImport.Inputs {
            .init(displayName: name, diskPath: disk.path, varsPath: vars.path,
                  vtpmStateDir: nil, memMiB: 4096, cpuCount: 2)
        }
    }

    private func invoke(_ arguments: [String]) throws {
        let process = Process()
        let output = Pipe()
        process.executableURL = helper
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let result = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, String(decoding: result, as: UTF8.self))
        if process.terminationStatus != 0 { throw CocoaError(.fileReadUnknown) }
    }

    private func overwrite(_ url: URL, prefix: String) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.write(contentsOf: Data(prefix.utf8))
        try handle.synchronize()
    }

    private func prefix(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return String(decoding: try handle.read(upToCount: 8) ?? Data(), as: UTF8.self)
    }

    private func restoredFixture(beforeSnapshot: (Fixture) throws -> Void = { _ in }) throws -> Fixture {
        let fixture = try Fixture()
        do {
            try beforeSnapshot(fixture)
            try invoke(["create", fixture.disk.path, fixture.vars.path, fixture.snapshot.path, "audit"])
            try overwrite(fixture.disk, prefix: "disk-new")
            try overwrite(fixture.vars, prefix: "vars-new")
            try invoke(["restore", fixture.snapshot.path, fixture.disk.path, fixture.vars.path])
            // Query the selected pair through the real native operation, without
            // reproducing managed directory identity or selection in Swift.
            let selected = fixture.root.appendingPathComponent("selected-check")
            try invoke(["create", fixture.disk.path, fixture.vars.path, selected.path, "audit"])
            XCTAssertEqual(try prefix(selected.appendingPathComponent("disk.raw")), "disk-old")
            XCTAssertEqual(try prefix(selected.appendingPathComponent("vars.fd")), "vars-old")
            try assertOriginals(fixture)
            return fixture
        } catch { fixture.remove(); throw error }
    }

    func testDuplicateCanLeaveHistoryBehindWithoutLosingTheRestoredPair() throws {
        let f = try LibraryMoveSelectionAssets()
        let vm = try f.configuration("dev", kind: "hvf-engine")
        let bundle = URL(fileURLWithPath: vm.bundlePath)
        let disk = try XCTUnwrap(vm.diskPath), vars = bundle.appendingPathComponent("metadata/hvf-vars.fd")
        let snapshot = bundle.appendingPathComponent("metadata/snapshots/then.snapshot")
        try invoke(["create", disk, vars.path, snapshot.path, vm.slug])
        try Data("placeholder".utf8).write(to: URL(fileURLWithPath: disk))
        try Data("placeholder".utf8).write(to: vars)
        try invoke(["restore", snapshot.path, disk, vars.path])
        let memory = snapshot.appendingPathExtension("state")
        try Data("memory".utf8).write(to: memory)
        try Data("data".utf8).write(to: bundle.appendingPathComponent("disks/data-1.raw"))
        for omit in [false, true] {
            let job = omit ? VMCloneJob(omittingSnapshotsIn: bundle) : VMCloneJob()
            let copy = VMLibrary.cloneWindowsHVF(name: omit ? "Current" : "Everything", template: vm,
                libraryRoot: f.libraryRoot, keyStore: VTPMDeletionTestKeyStore(), job: job)
            let target = URL(fileURLWithPath: try XCTUnwrap(copy?.bundlePath))
            let saved = target.appendingPathComponent("metadata/snapshots/then.snapshot")
            XCTAssertEqual(FileManager.default.fileExists(atPath: saved.path), !omit)
            XCTAssertEqual(FileManager.default.fileExists(atPath: saved.appendingPathExtension("state").path), !omit)
            XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("disks/data-1.raw")), Data("data".utf8))
            let check = target.appendingPathComponent("check")
            try invoke(["create", try XCTUnwrap(copy?.diskPath), target.appendingPathComponent("metadata/hvf-vars.fd").path,
                        check.path, vm.slug])
            XCTAssertEqual(try Data(contentsOf: check.appendingPathComponent("disk.raw")), f.diskBytes)
            XCTAssertEqual(try Data(contentsOf: check.appendingPathComponent("vars.fd")), f.varsBytes)
        }
        XCTAssertEqual(try Data(contentsOf: memory), Data("memory".utf8))
    }

    private func assertOriginals(_ fixture: Fixture) throws {
        XCTAssertEqual(try prefix(fixture.disk), "disk-new")
        XCTAssertEqual(try prefix(fixture.vars), "vars-new")
    }

    func testNoVarsImportCopiesSelectedGeneration() throws {
        let fixture = try restoredFixture()
        defer { fixture.remove() }
        var inputs = fixture.inputs("first")
        inputs.varsPath = ""
        let beforeDisk = try FileManager.default.attributesOfItem(atPath: fixture.disk.path)[.modificationDate] as? Date
        let beforeVars = try FileManager.default.attributesOfItem(atPath: fixture.vars.path)[.modificationDate] as? Date
        let first = try FirstRunImport.register(inputs, slug: "first",
            libraryRoot: fixture.root.appendingPathComponent("first-library"), snapshotHelper: helper)
        let layout = FirstRunImport.BundleLayout(bundleURL: URL(fileURLWithPath: first.bundlePath))
        XCTAssertEqual(try prefix(layout.diskURL), "disk-old")
        XCTAssertEqual(try prefix(layout.varsURL), "vars-old")
        try assertOriginals(fixture)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: fixture.disk.path)[.modificationDate] as? Date, beforeDisk)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: fixture.vars.path)[.modificationDate] as? Date, beforeVars)
    }

    func testNoVarsImportRefusesHeldNativeOwnership() throws {
        let fixture = try restoredFixture()
        defer { fixture.remove() }
        let owner = try HvfMediaLeaseSession(executable: helper, disk: fixture.disk.path, vars: fixture.vars.path)
        defer { owner.abort() }
        var inputs = fixture.inputs("first")
        inputs.varsPath = ""
        var withoutVarsMessage = ""
        XCTAssertThrowsError(try FirstRunImport.register(inputs, slug: "first",
            libraryRoot: fixture.root.appendingPathComponent("first-library"), snapshotHelper: helper)) {
                withoutVarsMessage = $0.localizedDescription
            }
        XCTAssertThrowsError(try FirstRunImport.register(fixture.inputs("with-vars"), slug: "with-vars",
            libraryRoot: fixture.root.appendingPathComponent("comparison-library"), snapshotHelper: helper)) {
                XCTAssertEqual($0.localizedDescription, withoutVarsMessage)
            }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("first-library/first").path))
        try assertOriginals(fixture)
        try owner.finish()
    }

    func testLegacyFixedVHDRegistrationImportsRestoredSectorsAndVars() throws {
        let fixture = try restoredFixture { source in
            // Older imports preserved the entire fixed VHD as disk.raw. Give this
            // single-sector disk a revision-1 fixed footer and its checksum.
            var raw = try Data(contentsOf: source.disk)
            raw.count = 512
            var footer = Data(count: 512)
            footer.replaceSubrange(0..<8, with: "conectix".utf8)
            footer[11] = 2
            footer[13] = 1
            footer.replaceSubrange(16..<24, with: repeatElement(UInt8.max, count: 8))
            footer[46] = 2  // Original capacity, 512 bytes, big-endian.
            footer[54] = 2  // Current capacity.
            footer[63] = 2  // Fixed disk.
            var checksum = (~footer.reduce(UInt32(0)) { $0 + UInt32($1) }).bigEndian
            withUnsafeBytes(of: &checksum) { footer.replaceSubrange(64..<68, with: $0) }
            try (raw + footer).write(to: source.disk)
        }
        defer { fixture.remove() }

        var diskOnly = fixture.inputs("first")
        diskOnly.varsPath = ""
        let first = try FirstRunImport.register(diskOnly, slug: "first",
            libraryRoot: fixture.root.appendingPathComponent("first-library"), snapshotHelper: helper)
        let firstLayout = FirstRunImport.BundleLayout(bundleURL: URL(fileURLWithPath: first.bundlePath))
        XCTAssertEqual(try Data(contentsOf: firstLayout.diskURL).count, 512)
        XCTAssertEqual(try prefix(firstLayout.diskURL), "disk-old")
        XCTAssertEqual(try prefix(firstLayout.varsURL), "vars-old")
        try assertOriginals(fixture)
    }

    func testImportCopiesSelectedGeneration() throws {
        let fixture = try restoredFixture()
        defer { fixture.remove() }
        XCTAssertNil(FirstRunImport.validate(fixture.inputs("first")))
        let first = try FirstRunImport.register(fixture.inputs("first"), slug: "first",
            libraryRoot: fixture.root.appendingPathComponent("first-library"), snapshotHelper: helper)
        let firstLayout = FirstRunImport.BundleLayout(bundleURL: URL(fileURLWithPath: first.bundlePath))
        XCTAssertEqual(try prefix(firstLayout.diskURL), "disk-old")
        XCTAssertEqual(try prefix(firstLayout.varsURL), "vars-old")
        try assertOriginals(fixture)
    }

    func testImportRefusesHeldNativeOwnership() throws {
        let fixture = try restoredFixture()
        defer { fixture.remove() }
        let owner = try HvfMediaLeaseSession(executable: helper, disk: fixture.disk.path, vars: fixture.vars.path)
        defer { owner.abort() }
        XCTAssertThrowsError(try FirstRunImport.register(fixture.inputs("first"), slug: "first",
            libraryRoot: fixture.root.appendingPathComponent("first-library"), snapshotHelper: helper))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: fixture.root.appendingPathComponent("first-library/first").path))
        try assertOriginals(fixture)
        try owner.finish()
    }
}
