import XCTest
@testable import BridgeVMControl

/// The irreversible-delete dialog must name the bundle that deletion actually
/// removes. Deleting a library VM recursively removes `<root>/<slug>/`, so a
/// managed bundle behind a stale saved absolute path is the entry's
/// `bundle.vmbridge`, never the stale path a user would check and find empty.
final class LibraryDeletionPromptTests: XCTestCase {
    private let engines = [("fast-vz", "fast"), ("hvf-engine", "win")]

    private func scratch() -> (temp: URL, root: URL) {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        return (temp, temp.appendingPathComponent("library", isDirectory: true))
    }

    private func config(_ slug: String, engine: String, bundlePath: String) -> VMConfig {
        var cfg = VMConfig(id: slug, name: slug, displayName: slug, backendKind: engine, bootMode: nil,
                           bundlePath: bundlePath, runnerPath: "", launchSpecPath: "", handoffPath: "",
                           sshKeyPath: "", sshUser: "", leasesPath: "", guestName: slug,
                           displayWidth: 1, displayHeight: 1)
        cfg.installPending = false
        return cfg
    }

    private func assertManaged(_ cfg: VMConfig, root: URL, names path: String, _ engine: String) {
        XCTAssertEqual(VMLibrary.deletionImpact(for: cfg, rootURL: root), .managedBundleDeleted, engine)
        XCTAssertEqual(VMLibrary.deletionTarget(for: cfg, rootURL: root)?.path, path, engine)
        let prompt = LibraryDeletionPrompt(config: cfg, rootURL: root)
        XCTAssertEqual(prompt.title, "Delete “\(cfg.name)”?", engine)
        XCTAssertEqual(prompt.confirmTitle, "Delete VM and Disk", engine)
        XCTAssertEqual(prompt.message,
                       "You can’t undo this. BridgeVM deletes the VM’s settings, disk and snapshots in \(path).", engine)
    }

    @MainActor func testMatchingNamesIdentifyTheMoveAndDeletionTargets() throws {
        let f = try LibraryDashboardNavigationFixture()
        defer { f.clean() }
        let library = f.library
        var a = config("original", engine: "hvf-engine", bundlePath: f.root.appendingPathComponent("original/bundle").path)
        var b = config("copy", engine: "hvf-engine", bundlePath: f.root.appendingPathComponent("서울 자료/bundle").path)
        a.name = "업무"
        b.name = a.name.decomposedStringWithCanonicalMapping
        library.vms = [a]
        XCTAssertNil(LibraryVMContextMenu(library: library, config: a).moveMessage)
        library.vms.append(b)
        for vm in [a, b] {
            let id = try XCTUnwrap(library.disambiguatingID(for: vm))
            let prompt = LibraryDeletionPrompt(config: vm, rootURL: f.root, registrationID: id)
            let ordinary = LibraryDeletionPrompt(config: vm, rootURL: f.root)
            XCTAssertTrue(prompt.title.contains("VM ID: \(vm.slug)"))
            XCTAssertEqual(prompt.message, ordinary.message)
            XCTAssertEqual(prompt.confirmTitle, ordinary.confirmTitle)
            let move = try XCTUnwrap(LibraryVMContextMenu(library: library, config: vm).moveMessage)
            XCTAssertTrue(move.contains("VM ID: \(vm.slug)"))
        }
    }

    func testStaleSavedPathNamesTheEntryBundleThatDeletionRemoves() throws {
        let (temp, root) = scratch()
        defer { try? FileManager.default.removeItem(at: temp) }
        for (engine, slug) in engines {
            let entryBundle = root.appendingPathComponent("\(slug)/bundle.vmbridge", isDirectory: true)
            try FileManager.default.createDirectory(at: entryBundle, withIntermediateDirectories: true)
            let stale = temp.appendingPathComponent("old-home/library/\(slug)/bundle.vmbridge").path
            let cfg = config(slug, engine: engine, bundlePath: stale)
            XCTAssertTrue(VMLibrary.save(cfg, rootURL: root))
            assertManaged(cfg, root: root, names: entryBundle.path, engine)
            XCTAssertFalse(LibraryDeletionPrompt(config: cfg, rootURL: root).message.contains(stale), engine)
        }
    }

    func testManagedBundleInsideTheEntryKeepsNamingItsSavedPath() throws {
        let (temp, root) = scratch()
        defer { try? FileManager.default.removeItem(at: temp) }
        for (engine, slug) in engines {
            let bundle = root.appendingPathComponent("\(slug)/bundle.vmbridge", isDirectory: true)
            try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
            let cfg = config(slug, engine: engine, bundlePath: bundle.path)
            XCTAssertTrue(VMLibrary.save(cfg, rootURL: root))
            assertManaged(cfg, root: root, names: bundle.path, engine)
        }
    }

    func testDataDisksDeletedWithTheVMAreNamed() {
        let (_, root) = scratch()
        var cfg = config("win", engine: "hvf-engine", bundlePath: root.appendingPathComponent("win/bundle.vmbridge").path)
        cfg.dataDisks = ["data-1.raw"]
        XCTAssertTrue(LibraryDeletionPrompt(config: cfg, rootURL: root).message.contains("settings, system disk, 1 data disk and snapshots in"))
        cfg.dataDisks = ["data-1.raw", "data-2.raw"]
        XCTAssertTrue(LibraryDeletionPrompt(config: cfg, rootURL: root).message.contains("system disk, 2 data disks and snapshots"))
        cfg.bundlePath = "/Volumes/Away/win/bundle.vmbridge"
        XCTAssertEqual(LibraryDeletionPrompt(config: cfg, rootURL: root).message, "The VM’s files stay in /Volumes/Away/win/bundle.vmbridge.")
    }

    func testExternalRegistrationNamesNoTargetAndTheKeptBundle() throws {
        let (temp, root) = scratch()
        defer { try? FileManager.default.removeItem(at: temp) }
        for (engine, slug) in engines {
            let external = temp.appendingPathComponent("external/\(slug)/bundle.vmbridge", isDirectory: true)
            try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
            let cfg = config(slug, engine: engine, bundlePath: external.path)
            XCTAssertTrue(VMLibrary.save(cfg, rootURL: root))
            XCTAssertEqual(VMLibrary.deletionImpact(for: cfg, rootURL: root), .registrationOnly, engine)
            XCTAssertNil(VMLibrary.deletionTarget(for: cfg, rootURL: root), engine)
            let prompt = LibraryDeletionPrompt(config: cfg, rootURL: root)
            XCTAssertEqual(prompt.title, "Remove “\(cfg.name)” from the library?", engine)
            XCTAssertEqual(prompt.confirmTitle, "Remove from Library", engine)
            XCTAssertEqual(prompt.message,
                           "The VM’s files stay in \(external.path).", engine)
        }
    }

    /// The path stays so people can find the files; under the home folder it starts with ~.
    func testAPathInTheHomeFolderIsShownWithATilde() {
        let (_, root) = scratch()
        let bundle = NSHomeDirectory() + "/BridgeVM External/win/bundle.vmbridge"
        let prompt = LibraryDeletionPrompt(config: config("win", engine: "hvf-engine", bundlePath: bundle), rootURL: root)
        XCTAssertEqual(prompt.message,
                       "The VM’s files stay in ~/BridgeVM External/win/bundle.vmbridge.")
    }

    /// Fast VZ deletes the entry directly, so the named target can be checked
    /// against what the real deletion leaves behind.
    func testFastVZDeletionRemovesTheNamedTargetAndKeepsExternalBundles() throws {
        let (temp, root) = scratch()
        defer { try? FileManager.default.removeItem(at: temp) }
        let entryBundle = root.appendingPathComponent("stale/bundle.vmbridge", isDirectory: true)
        try FileManager.default.createDirectory(at: entryBundle, withIntermediateDirectories: true)
        try Data("disk".utf8).write(to: entryBundle.appendingPathComponent("disk"))
        let stale = config("stale", engine: "fast-vz", bundlePath: temp.appendingPathComponent("gone/bundle.vmbridge").path)
        let external = temp.appendingPathComponent("external/ext/bundle.vmbridge", isDirectory: true)
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        let ext = config("ext", engine: "fast-vz", bundlePath: external.path)
        XCTAssertTrue(VMLibrary.save(stale, rootURL: root) && VMLibrary.save(ext, rootURL: root))
        let target = try XCTUnwrap(VMLibrary.deletionTarget(for: stale, rootURL: root))
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
        XCTAssertTrue(LibraryDeletionProtection.delete(stale, rootURL: root))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertTrue(LibraryDeletionProtection.delete(ext, rootURL: root))
        XCTAssertTrue(FileManager.default.fileExists(atPath: external.path))
    }
}
