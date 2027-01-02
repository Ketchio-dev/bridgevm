import Foundation
import XCTest
@testable import BridgeVMControl

final class NativeCLICreateWindowsTests: XCTestCase {
    func testCreatesOwnedPendingRegistrationAndReturnsNoMediaPath() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let request = fixture.request(name: "개발 VM")
        let result = try NativeCLICreateWindows.create(request, drivers: .synthetic, libraryRoot: fixture.library)
        let saved = try NativeLibraryReader.readConfig(rootURL: fixture.library, id: result.id)
        let pending = try XCTUnwrap(HvfWindowsInstallRequest.load(bundlePath: saved.bundlePath))

        XCTAssertEqual(result.schema, "bridgevm.app-create-windows.v3")
        XCTAssertEqual(result.id, "개발-vm")
        XCTAssertEqual(result.displayName, "개발 VM")
        XCTAssertEqual(result.backendKind, "hvf-engine")
        XCTAssertEqual(result.bootMode, "windows-hvf")
        XCTAssertTrue(result.installPending)
        XCTAssertTrue(saved.installPending == true)
        XCTAssertEqual(pending.diskGiB, 64)
        // The launch reads guestResolution, not displayWidth/Height: --resolution must land there.
        XCTAssertEqual(saved.guestResolution, "1440x900")
        XCTAssertEqual(HvfGuestResolutionPicker.firmwareMode(saved.guestResolution), "1440x900")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: pending.isoPath)), fixture.isoBytes)
        XCTAssertNotEqual(pending.isoPath, fixture.iso.path)

        let encoded = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
        XCTAssertFalse(encoded.contains(fixture.iso.path))
        XCTAssertFalse(encoded.lowercased().contains("isopath"))
        XCTAssertTrue(result.text(libraryRoot: fixture.library).contains("bridgevm app install \(result.id) --library '\(fixture.library.path)'"))
        XCTAssertFalse(result.text(libraryRoot: VMLibrary.root).contains("--library"))
        XCTAssertFalse(encoded.contains(fixture.library.path))
    }

    func testReplacementDuringDriverDownloadRequiresCheckingTheNewISO() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let inspected = try XCTUnwrap(HvfMediaFileVersion(resolving: fixture.iso.path))
        try fixture.isoBytes.write(to: fixture.iso, options: .atomic)
        XCTAssertThrowsError(try NativeCLICreateWindows.create(fixture.request(name: "Changed"), drivers: .synthetic,
            inspectedISO: inspected, libraryRoot: fixture.library)) {
            XCTAssertEqual($0.localizedDescription, CreateFailure.isoChanged)
        }
        XCTAssertTrue(VMLibrary.list(rootURL: fixture.library).isEmpty)
    }

    func testLocationKeepsTheLibraryAndExistingMediaIndependent() throws {
        let f = try Fixture(); defer { f.remove() }
        let files = FileManager.default
        let first = try NativeCLICreateWindows.create(f.request(name: "Work"), drivers: .synthetic, libraryRoot: f.library)
        let entry = f.library.appendingPathComponent(first.id)
        let registration = entry.appendingPathComponent("vm.json")
        let before = try Data(contentsOf: registration)
        let storage = f.root.appendingPathComponent("외장 드라이브")
        let occupied = storage.appendingPathComponent("work-2")
        try files.createDirectory(at: occupied, withIntermediateDirectories: true)
        let keep = occupied.appendingPathComponent("keep.txt")
        try Data([3]).write(to: keep)
        let alias = f.root.appendingPathComponent("alias")
        try files.createSymbolicLink(at: alias, withDestinationURL: storage)
        let libraryAlias = f.root.appendingPathComponent("library-alias")
        try files.createSymbolicLink(at: libraryAlias, withDestinationURL: f.library)
        func parse(_ location: URL) throws -> NativeCLIOptions {
            try NativeCLIOptions.parse(arguments: ["create-windows", "Work", "--iso", f.iso.path,
                "--location", location.path, "--library", libraryAlias.path]).resolvingLibrarySymlinks()
        }
        let options = try parse(alias)
        guard case let .createWindows(request) = options.command else { return XCTFail("wrong command") }
        let second = try NativeCLICreateWindows.create(request, drivers: .synthetic, libraryRoot: options.libraryRoot)
        XCTAssertEqual(second.id, "work-3")
        let saved = try NativeLibraryReader.readConfig(rootURL: options.libraryRoot, id: second.id)
        let target = storage.resolvingSymlinksInPath().appendingPathComponent("work-3/bundle.vmbridge")
        XCTAssertEqual(saved.bundlePath, target.path)
        let pending = try XCTUnwrap(HvfWindowsInstallRequest.load(bundlePath: saved.bundlePath))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: pending.isoPath)), f.isoBytes)
        XCTAssertFalse(files.fileExists(atPath: storage.appendingPathComponent("work-3/vm.json").path))
        XCTAssertEqual(try Data(contentsOf: registration), before)
        XCTAssertEqual(try Data(contentsOf: keep), Data([3]))
        XCTAssertEqual(try Data(contentsOf: f.iso), f.isoBytes)
        let missing = storage.appendingPathComponent("missing")
        XCTAssertThrowsError(try parse(missing))
        XCTAssertFalse(files.fileExists(atPath: missing.path))
        XCTAssertThrowsError(try parse(entry))
        let differentlyCasedEntry = f.library.appendingPathComponent("WORK")
        if files.fileExists(atPath: differentlyCasedEntry.path) { XCTAssertThrowsError(try parse(differentlyCasedEntry)) }
        XCTAssertThrowsError(try parse(alias.appendingPathComponent("work-3/bundle.vmbridge/metadata")))
        let otherCase = storage.appendingPathComponent("WORK-3/BUNDLE.VMBRIDGE")
        if files.fileExists(atPath: otherCase.path) { XCTAssertThrowsError(try parse(otherCase)) }
        XCTAssertNoThrow(try parse(libraryAlias))
    }

    func testSharingCanBeDisabledIndependentlyBeforeInstallation() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        for flag in ["--no-clipboard", "--no-shared-folder", "--share-to-windows"] {
            let parsed = try NativeCLICreateWindowsParser.parse(
                arguments: ["create-windows", "Dev", "--iso", fixture.iso.path, flag],
                defaultLibrary: fixture.library, hostCPU: 8)
            guard case .createWindows(let request) = parsed.command else { return XCTFail("wrong command") }
            let result = try NativeCLICreateWindows.create(request, drivers: .synthetic, libraryRoot: fixture.library)
            let saved = try NativeLibraryReader.readConfig(rootURL: fixture.library, id: result.id)
            XCTAssertEqual(saved.sharesClipboard, flag != "--no-clipboard")
            XCTAssertEqual(saved.sharedFolder != nil, flag != "--no-shared-folder")
            XCTAssertEqual(saved.sharedFolder?.toWindowsOnly == true, flag == "--share-to-windows")
            XCTAssertTrue(result.networkEnabled)
        }
    }

    func testEquivalentNameSpellingsCreateDistinctIDsThatRoundTripThroughInventory() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let name = "Studio 한글"
        let otherSpelling = name.decomposedStringWithCanonicalMapping
        let first = try NativeCLICreateWindows.create(fixture.request(name: name), drivers: .synthetic, libraryRoot: fixture.library)
        let second = try NativeCLICreateWindows.create(fixture.request(name: otherSpelling), drivers: .synthetic, libraryRoot: fixture.library)
        XCTAssertEqual(Data(first.id.utf8), Data("studio-한글".utf8))
        XCTAssertEqual(Data(second.id.utf8), Data("studio-한글-2".utf8))
        XCTAssertEqual(Data(second.displayName.utf8), Data(otherSpelling.utf8))
        let listed = try NativeLibraryReader.snapshot(rootURL: fixture.library)
        XCTAssertEqual(listed.records.map { Data($0.id.utf8) }, [Data(first.id.utf8), Data(second.id.utf8)])
        for created in [first, second] {
            let alias = created.id.decomposedStringWithCanonicalMapping
            let inspected = try NativeLibraryReader.snapshot(rootURL: fixture.library, id: alias)
            XCTAssertEqual(inspected.records.map { Data($0.id.utf8) }, [Data(created.id.utf8)])
        }
    }

    /// A VM whose folder name is decomposed (a name pasted from a file name) is given out in composed form, and
    /// `status <ID>` with that ID must match the app's running copy: it said the settings changed since the start,
    /// so vmctl.py refused every guest command for that VM.
    func testStatusOfADecomposedFolderMatchesTheAppsRun() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let created = try NativeCLICreateWindows.create(
            fixture.request(name: "Studio 한글".decomposedStringWithCanonicalMapping), drivers: .synthetic, libraryRoot: fixture.library)
        XCTAssertEqual(Data(created.id.utf8), Data("studio-한글".utf8))
        let appConfig = try XCTUnwrap(VMLibrary.scan(rootURL: fixture.library).configs.first { $0.slug == created.id })
        XCTAssertNotEqual(Data(appConfig.slug.utf8), Data(created.id.utf8), "precondition: the folder is decomposed")
        let handle = try NativeRuntimeLibraryHandle.open(rootURL: fixture.library, create: false)
        let saved = NativeCLIStatusConfiguration.read(library: handle, id: created.id)
        XCTAssertEqual(saved.state, .present)
        XCTAssertEqual(saved.digest, try NativeRuntimeConfigurationIdentity.digest(config: appConfig))
    }

    /// A library folder that is a symlink (VMs moved to another drive): list and inspect see the VMs in it,
    /// as start, stop and status already do, and create's read-back of the VM it made works.
    func testListInspectAndCreateReadBackWorkThroughASymlinkedLibrary() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let actual = fixture.root.appendingPathComponent("actual", isDirectory: true)
        try FileManager.default.createDirectory(at: actual, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: fixture.library, withDestinationURL: actual)
        let options = try NativeCLIOptions.parse(arguments: ["list", "--json", "--library", fixture.library.path])
            .resolvingLibrarySymlinks()
        let created = try NativeCLICreateWindows.create(fixture.request(name: "Dev VM"), drivers: .synthetic, libraryRoot: options.libraryRoot)
        XCTAssertTrue(FileManager.default.fileExists(atPath: actual.appendingPathComponent("\(created.id)/vm.json").path))
        XCTAssertEqual(NativeCLI.run(arguments: ["list", "--json", "--library", fixture.library.path]), 0)
        XCTAssertEqual(NativeCLI.run(arguments: ["inspect", created.id, "--json", "--library", fixture.library.path]), 0)
    }

    private struct Fixture {
        let root: URL
        let library: URL
        let iso: URL
        let isoBytes = Data("tiny-owned-iso".utf8)
        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            library = root.appendingPathComponent("library", isDirectory: true)
            iso = root.appendingPathComponent("Windows.iso")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try isoBytes.write(to: iso)
        }
        func request(name: String) -> NativeCLICreateWindowsOptions {
            .init(name: name, isoPath: iso.path, diskGiB: 64, memoryMiB: 6_144,
                  cpuCount: 4, resolution: .init(width: 1440, height: 900), networkEnabled: true)
        }
        func remove() { try? FileManager.default.removeItem(at: root) }
    }
}
