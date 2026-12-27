import XCTest
@testable import BridgeVMControl

@MainActor
final class NativeCLIDataDiskTests: XCTestCase {
    func testRequiresExactDiskIDAndAbsoluteDirectory() throws {
        XCTAssertEqual(try NativeCLIOptions.parse(arguments: ["data-disk-list", "demo", "--json"]).command, .dataDiskList("demo"))
        XCTAssertEqual(try NativeCLIOptions.parse(arguments: ["data-disk-export", "demo", "data-2.raw", "/Mac copies"]).command,
                       .dataDiskExport("demo", "data-2.raw", URL(fileURLWithPath: "/Mac copies", isDirectory: true)))
        for tail in [["data-2.raw"], ["../data-2.raw", "/tmp"], ["hvf-target.raw", "/tmp"], ["1", "/tmp"], ["data-2.raw", "relative"]] {
            XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: ["data-disk-export", "demo"] + tail))
        }
    }

    func testExportUsesConfiguredIDsWithoutImplicitFallbackAndRefusesInUseMedia() throws {
        let f = try HvfRuntimeSessionStoreFixture(); defer { f.clean() }
        var vm = f.config(); vm.bootMode = HvfLinuxGuest.bootMode
        vm.dataDisks = ["data-8.raw", "data-2.raw", "data-2.raw", "../other.raw"]
        f.save(vm)
        let files = FileManager.default, bundle = URL(fileURLWithPath: vm.bundlePath)
        let source = HvfDataDisks.url("data-2.raw", bundlePath: vm.bundlePath)
        let folder = f.root.appendingPathComponent("사본")
        let helper = f.repoRoot.appendingPathComponent("target/release/examples/snapshot_pair_cli")
        let media = HvfMediaLeaseSession.finalMediaPaths(vm)
        for dir in [source.deletingLastPathComponent(), helper.deletingLastPathComponent(), folder] {
            try files.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try files.copyItem(at: HvfMediaImportTestSupport.helper, to: helper)
        try Data([3]).write(to: URL(fileURLWithPath: media.disk))
        try Data([4]).write(to: URL(fileURLWithPath: media.vars))
        let raw = Data(repeating: 6, count: 4096)
        try raw.write(to: source)
        try raw.write(to: HvfDataDisks.url("data-3.raw", bundlePath: vm.bundlePath))
        let listing = NativeCLIDataDisks.list(rootURL: f.root, id: vm.slug)
        XCTAssertTrue(listing.complete)
        XCTAssertEqual(listing.disks?.map(\.id), ["data-8.raw", "data-2.raw"])
        XCTAssertEqual(listing.disks?.map(\.bytes), [nil, 4096])
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(listing), as: UTF8.self).contains("bundle"))
        func export(_ id: String, into destination: URL? = nil) -> NativeCLIDataDisks {
            .export(rootURL: f.root, id: vm.slug, diskID: id, to: destination ?? folder, repoRoot: f.repoRoot)
        }
        XCTAssertFalse(export("data-8.raw").complete)
        XCTAssertFalse(export("data-3.raw").complete, "Not configured")
        XCTAssertFalse(export("data-2.raw", into: bundle).complete)
        let lease = try HvfMediaLeaseSession(executable: helper, disk: media.disk, vars: media.vars)
        XCTAssertFalse(export("data-2.raw").complete)
        try lease.finish()
        let suspended = HvfSuspend.stateURL(bundlePath: bundle.path)
        try Data([5]).write(to: suspended)
        XCTAssertFalse(export("data-2.raw").complete)
        try files.removeItem(at: suspended)
        XCTAssertTrue(try files.contentsOfDirectory(atPath: folder.path).isEmpty)
        let first = export("data-2.raw")
        let output = URL(fileURLWithPath: try XCTUnwrap(first.outputPath, first.text))
        XCTAssertEqual(try Data(contentsOf: output), raw)
        try Data([7]).write(to: output)
        let second = export("data-2.raw")
        XCTAssertTrue(second.complete, second.text)
        XCTAssertNotEqual(first.outputPath, second.outputPath)
        XCTAssertEqual(try Data(contentsOf: output), Data([7]))
        XCTAssertEqual(try Data(contentsOf: source), raw)
        XCTAssertTrue(VMLibrary.isCurrentRegistration(vm, rootURL: f.root))
    }
}
