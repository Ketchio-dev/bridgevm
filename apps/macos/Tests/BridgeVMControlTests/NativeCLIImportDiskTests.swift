import XCTest
@testable import BridgeVMControl

final class NativeCLIImportDiskTests: XCTestCase {
    func testLinuxDiskUsesTheSelectedPairAndDoesNotCreateAWindowsShare() throws {
        let f = try FirstRunImportTransactionFixture()
        defer { f.remove() }
        let args = ["--json", "--library", f.library.path, "import-linux", "imported", "--disk", f.disk.path,
                    "--vars", f.vars.path, "--no-network", "--no-clipboard"]
        let options = try NativeCLIOptions.parse(arguments: args)
        guard case let .importDisk(inputs) = options.command else { return XCTFail("wrong command") }
        let result = NativeCLIImportDisk.run(inputs, libraryRoot: options.libraryRoot, helper: HvfMediaImportTestSupport.helper)
        XCTAssertTrue(result.complete, result.text)
        XCTAssertEqual(result.schema, "bridgevm.app-import-linux.v1")
        XCTAssertNil(result.warning)
        let saved = try NativeLibraryReader.readConfig(rootURL: f.library, id: XCTUnwrap(result.id))
        XCTAssertTrue(saved.isLinux)
        XCTAssertNil(saved.isoPath)
        XCTAssertNil(saved.sharedFolder)
        XCTAssertFalse(saved.sharesClipboard)
        XCTAssertEqual(saved.networkEnabled, false)
        try f.assertPersisted()
    }

    func testImportLocationCanBeOnAnotherDriveWithoutChangingTheLibrary() throws {
        let f = try FirstRunImportTransactionFixture(); defer { f.remove() }
        let files = FileManager.default
        let storage = f.root.appendingPathComponent("other drive")
        let occupied = storage.appendingPathComponent("imported")
        try files.createDirectory(at: occupied, withIntermediateDirectories: true)
        let keep = occupied.appendingPathComponent("keep.txt")
        try Data([7]).write(to: keep)
        let args = ["import-linux", "imported", "--disk", f.disk.path, "--vars", f.vars.path, "--library", f.library.path]
        for extra in [["--location", "relative"], ["--location", f.disk.path],
                      ["--location", storage.path, "--location", storage.path]] {
            XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: args + extra))
        }
        let options = try NativeCLIOptions.parse(arguments: args + ["--location", storage.path])
        guard case let .importDisk(inputs) = options.command else { return XCTFail("wrong command") }
        let result = NativeCLIImportDisk.run(inputs, libraryRoot: options.libraryRoot, helper: HvfMediaImportTestSupport.helper)
        XCTAssertEqual(result.id, "imported-2")
        let saved = try NativeLibraryReader.readConfig(rootURL: f.library, id: XCTUnwrap(result.id))
        let bundle = storage.resolvingSymlinksInPath().appendingPathComponent("imported-2/bundle")
        XCTAssertEqual(saved.bundlePath, bundle.path)
        let layout = FirstRunImport.BundleLayout(bundleURL: bundle)
        XCTAssertEqual(try Data(contentsOf: layout.diskURL), try Data(contentsOf: f.disk))
        XCTAssertEqual(try Data(contentsOf: layout.varsURL), try Data(contentsOf: f.vars))
        XCTAssertEqual(try Data(contentsOf: keep), Data([7]))
        try f.assertSources()
    }

    func testLinuxImportRejectsInstallerInsteadOfCreatingAnEmptyDisk() throws {
        let f = try FirstRunImportTransactionFixture()
        defer { f.remove() }
        try (Data(count: 0x8001) + Data("CD001".utf8)).write(to: f.disk)
        let args = ["import-linux", "imported", "--disk", f.disk.path]
        let options = try NativeCLIOptions.parse(arguments: args)
        guard case let .importDisk(inputs) = options.command else { return XCTFail("wrong command") }
        XCTAssertTrue(inputs.shareClipboard && inputs.networkEnabled)
        XCTAssertFalse(inputs.shareFolder)
        let result = NativeCLIImportDisk.run(inputs, libraryRoot: f.library, helper: HvfMediaImportTestSupport.helper)
        XCTAssertFalse(result.complete)
        XCTAssertNil(result.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.entry.path))
        XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: args + ["--iso", f.disk.path]))
        XCTAssertEqual(try NativeCLIOptions.parse(arguments: ["status", "import-linux"]).command, .status("import-linux"))
    }

    func testImportCopiesTheSelectedPairWithoutStartingOrReplacingTheVM() throws {
        let f = try FirstRunImportTransactionFixture()
        defer { f.remove() }
        let args = ["--library", f.library.path, "import-windows", "imported", "--disk", f.disk.path,
                    "--vars", f.vars.path, "--no-network", "--no-clipboard", "--no-shared-folder",
                    "--cpus", "1", "--memory-mib", "4096", "--json"]
        let options = try NativeCLIOptions.parse(arguments: args)
        guard case let .importDisk(inputs) = options.command else { return XCTFail("wrong command") }
        XCTAssertTrue(options.json)
        XCTAssertEqual(options.libraryRoot.path, f.library.path)
        let result = NativeCLIImportDisk.run(inputs, libraryRoot: options.libraryRoot, helper: HvfMediaImportTestSupport.helper)
        XCTAssertTrue(result.complete)
        let id = try XCTUnwrap(result.id)
        XCTAssertEqual(id, "imported")
        XCTAssertNil(result.warning)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(result), as: UTF8.self).contains(f.root.path))
        let saved = try NativeLibraryReader.readConfig(rootURL: f.library, id: id)
        XCTAssertEqual(saved.cpuCount, 1)
        XCTAssertEqual(saved.memMiB, 4096)
        XCTAssertEqual(saved.networkEnabled, false)
        XCTAssertFalse(saved.sharesClipboard)
        XCTAssertNil(saved.sharedFolder)
        let duplicate = NativeCLIImportDisk.run(inputs, libraryRoot: f.library, helper: HvfMediaImportTestSupport.helper)
        XCTAssertFalse(duplicate.complete)
        XCTAssertNil(duplicate.id)
        XCTAssertNotNil(duplicate.unavailableReason)
        try f.assertPersisted()
    }

    func testImportWithoutVariablesUsesTheBootSeedAndReportsMissingBootPartition() throws {
        let f = try FirstRunImportTransactionFixture()
        defer { f.remove() }
        var inputs = f.inputs()
        inputs.varsPath = ""
        inputs.shareFolder = false
        let result = NativeCLIImportDisk.run(inputs, libraryRoot: f.library, helper: HvfMediaImportTestSupport.helper)
        XCTAssertEqual(result.warning, HvfWindowsImportNotice.noESP)
        let saved = try NativeLibraryReader.readConfig(rootURL: f.library, id: XCTUnwrap(result.id))
        let vars = FirstRunImport.BundleLayout(bundleURL: URL(fileURLWithPath: saved.bundlePath)).varsURL
        XCTAssertEqual(try vars.resourceValues(forKeys: [.fileSizeKey]).fileSize, Int(VMLibrary.windowsHVFVarsBytes))
    }

    func testImportFitsTheHostAndKeepsTheCreateSheetSharingDefaults() throws {
        let args = ["import-windows", "VM", "--disk", "/test.raw"]
        func parse(_ extra: [String]) throws -> NativeCLIOptions {
            try NativeCLICreateWindowsParser.parse(arguments: args + extra, defaultLibrary: VMLibrary.root,
                hostCPU: 3, hostMemoryBytes: 8 << 30)
        }
        guard case let .importDisk(inputs) = try parse([]).command else { return XCTFail("wrong command") }
        XCTAssertEqual(inputs.memMiB, 4096)
        XCTAssertEqual(inputs.cpuCount, 2)
        XCTAssertTrue(inputs.networkEnabled && inputs.shareClipboard && inputs.shareFolder)
        XCTAssertFalse(inputs.shareToWindowsOnly)
        guard case let .importDisk(oneWay) = try parse(["--share-to-windows"]).command else { return XCTFail("wrong command") }
        XCTAssertTrue(oneWay.shareFolder && oneWay.shareToWindowsOnly)
        XCTAssertThrowsError(try parse(["--share-to-windows", "--no-shared-folder"]))
        XCTAssertThrowsError(try parse(["--memory-mib", "8192"]))
    }

    func testImportIsNotAnInstallerAndNeverTakesSecrets() throws {
        let args = ["import-windows", "Dev VM", "--disk", "/media/Windows disk.raw"]
        for flags in [["--iso", "/image.iso"], ["--edition", "Pro"], ["--vars", "relative.fd"],
                      ["--disk", "/other.raw"], ["--vtpm-recovery-code", "not-a-key"]] {
            XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: args + flags))
        }
        XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: ["import-windows", "VM", "--disk", "../disk.raw"]))
        XCTAssertEqual(try NativeCLIOptions.parse(arguments: ["inspect", "import-windows"]).command, .inspect("import-windows"))
        guard case let .importDisk(inputs) = try NativeCLIOptions.parse(arguments: args).command else {
            return XCTFail("wrong command")
        }
        XCTAssertEqual(inputs.varsPath, "")
        XCTAssertNil(inputs.vtpmStateDir)
    }
}
