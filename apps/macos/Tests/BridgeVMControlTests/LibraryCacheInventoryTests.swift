import XCTest
@testable import BridgeVMControl

final class LibraryCacheInventoryTests: XCTestCase {
    func testCacheNameDoesNotHideRegistrationsAliasesOrOtherInvalidEntries() throws {
        for kind in ["record", "record-link", "alias", "other", "lowercase"] {
            let fm = FileManager.default
            let root = fm.temporaryDirectory.resolvingSymlinksInPath()
                .appendingPathComponent("cache-inventory-negative-" + UUID().uuidString)
            try fm.createDirectory(at: root, withIntermediateDirectories: false)
            defer { try? fm.removeItem(at: root) }
            let name = kind == "other" ? "Not Canonical" : kind == "lowercase" ? "derived" : "Derived"
            let entry = root.appendingPathComponent(name)
            if kind == "alias" {
                try fm.createSymbolicLink(at: entry, withDestinationURL: root.appendingPathComponent("missing"))
            } else {
                try fm.createDirectory(at: entry, withIntermediateDirectories: false)
                if kind == "record" { try Data("{}".utf8).write(to: entry.appendingPathComponent("vm.json")) }
                if kind == "record-link" {
                    try fm.createSymbolicLink(at: entry.appendingPathComponent("vm.json"),
                        withDestinationURL: root.appendingPathComponent("missing"))
                }
            }
            XCTAssertFalse(VMLibraryInternalEntries.isSourceCache(entry))
            let expectedEntry = URL(fileURLWithPath: try LibraryWarningPhysicalPath.of(root)).appendingPathComponent(name)
            XCTAssertEqual(VMLibrary.scan(rootURL: root).issues.map { $0.entry.path }, [expectedEntry.path])
            XCTAssertEqual(try NativeLibraryReader.snapshot(rootURL: root).issues.count, 1)
        }
    }

    func testOwnSourceCacheIsNotReportedAsAnUnsafeVMEntry() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("cache-inventory-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let cache = root.appendingPathComponent("Derived/WindowsInstallSources")
        try fm.createDirectory(at: cache, withIntermediateDirectories: true)
        let gui = VMLibrary.scan(rootURL: root)
        let cli = try NativeLibraryReader.snapshot(rootURL: root)
        XCTAssertTrue(gui.configs.isEmpty)
        XCTAssertTrue(cli.records.isEmpty)
        XCTAssertTrue(gui.issues.isEmpty, "Internal source cache is not a malformed VM: \(gui.issues)")
        XCTAssertTrue(cli.issues.isEmpty, "Internal source cache is not an unsafe VM: \(cli.issues)")
        _ = LibraryInitialScan.perform(rootURL: root, migrateLegacy: false)
        XCTAssertFalse(fm.fileExists(atPath: cache.path), "Setup disks of 0.1 take about 8 GB each")
    }
}
