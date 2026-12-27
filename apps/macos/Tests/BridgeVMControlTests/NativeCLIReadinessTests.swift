import Foundation
import XCTest
@testable import BridgeVMControl

final class NativeCLIReadinessTests: XCTestCase {
    private func fixture(backend: String = "hvf-engine", pending: Bool? = nil) throws -> (URL, VMConfig) {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("native-readiness-" + UUID().uuidString)
        let entry = root.appendingPathComponent("개발-vm")
        try FileManager.default.createDirectory(at: entry, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        var config = VMConfig(id: "stale-persisted-id", name: "개발", displayName: "개발 Windows",
            backendKind: backend, bootMode: "windows-hvf",
            bundlePath: entry.appendingPathComponent("bundle.vmbridge").path,
            runnerPath: "", launchSpecPath: "", handoffPath: "", sshKeyPath: "",
            sshUser: "", leasesPath: "", guestName: "Windows", displayWidth: 1280, displayHeight: 800,
            installPending: pending, memMiB: 6144, cpuCount: 4, experimental3DAllowed: false)
        try JSONEncoder().encode(config).write(to: entry.appendingPathComponent("vm.json"))
        config.id = "개발-vm"
        return (root, config)
    }

    private func contents(_ root: URL) throws -> [String: Data] {
        let names = try XCTUnwrap(FileManager.default.enumerator(atPath: root.path)?.allObjects as? [String])
        return try Dictionary(uniqueKeysWithValues: names.sorted().map { name in
            let url = root.appendingPathComponent(name)
            let directory = try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
            return (name + (directory ? "/" : ""), directory ? Data() : try Data(contentsOf: url))
        })
    }

    func testReadinessOptionsAcceptExactUnicodeIDAndFlagsInAnyOrder() throws {
        let root = URL(fileURLWithPath: "/private/tmp/native-readiness-missing", isDirectory: true)
        for args in [["readiness", "개발-vm", "--json", "--library", root.path],
                     ["--library", root.path, "readiness", "--json", "개발-vm"]] {
            let options = try NativeCLIOptions.parse(arguments: args)
            XCTAssertEqual(options.command, .readiness("개발-vm"))
            XCTAssertEqual(options.libraryRoot, root)
            XCTAssertTrue(options.json)
            XCTAssertFalse(options.showHelp)
        }
        for args in [["readiness"], ["readiness", "../vm"], ["readiness", "Not Canonical"],
                     ["readiness", "vm", "extra"], ["readiness", "vm", "--json", "--json"]] {
            XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: args))
        }
    }

    func testHelpPreservesProtocolMarkerAndPlainWords() throws {
        let (root, _) = try fixture()
        let missing = root.appendingPathComponent("missing")
        let before = try contents(root)
        let options = try NativeCLIOptions.parse(arguments: ["readiness", "--help"], defaultLibrary: missing)
        XCTAssertTrue(options.showHelp)
        // Help speaks of Windows VMs and the VM BridgeVM started, not of internal parts.
        for term in ["own-HVF", "supervisor", "owned run", "retained runner", "backend", "helper", "unobserved",
                     "release gate", "cancelled"] {
            XCTAssertFalse(NativeCLI.help.contains(term), term)
        }
        XCTAssertEqual(try contents(root), before)
    }

    func testReadinessDistinguishesAnAbsentVMFolderFromMissingFilesInsideIt() throws {
        let (root, config) = try fixture()
        let engine = try XCTUnwrap(HvfEngineConfig.libraryVM(config, rootURL: root))
        func advice(_ code: String) throws -> String {
            try XCTUnwrap(engine.readiness(repoRoot: root).launchBlockers.first { $0.code == code }).summary
        }
        XCTAssertTrue(try advice("target-disk-missing").contains("whole folder"))
        XCTAssertFalse(try advice("uefi-vars-missing").contains("backup copy"))

        try FileManager.default.createDirectory(atPath: config.bundlePath, withIntermediateDirectories: true)
        XCTAssertTrue(try advice("target-disk-missing").contains("hvf-target.raw"))
        XCTAssertTrue(try advice("uefi-vars-missing").contains("backup copy"))
    }

    func testMissingPrerequisitesPreserveAppIssueCodesScopesAndSummariesWithoutWrites() throws {
        let (root, config) = try fixture()
        let repo = root.appendingPathComponent("absent-repo")
        let before = try contents(root)
        let app = try XCTUnwrap(HvfEngineConfig.libraryVM(config, rootURL: root)).readiness(repoRoot: repo)
        let result = try NativeCLIReadiness.snapshot(rootURL: root, id: config.slug, repoRoot: repo)
        XCTAssertEqual(result.id, "개발-vm")
        XCTAssertTrue(result.engineChecksPerformed)
        XCTAssertFalse(result.launchReady)
        XCTAssertEqual(result.launchBlockers, app.launchBlockers.map(NativeCLIReadinessIssue.init))
        XCTAssertEqual(result.releaseBlockers, app.releaseBlockers.map(NativeCLIReadinessIssue.init))
        XCTAssertTrue(result.launchBlockers.contains { $0.code == "target-disk-missing" })
        XCTAssertTrue(result.launchBlockers.contains { $0.code == "uefi-vars-missing" })
        XCTAssertTrue(result.releaseBlockers.allSatisfy { $0.scope == "release" })
        XCTAssertTrue(result.launchBlockers.allSatisfy { $0.scope == "launch" })
        XCTAssertFalse(result.releaseBlockers.isEmpty)
        XCTAssertEqual(try contents(root), before)
        let encoded = try JSONEncoder().encode(result)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(object["schema"] as? String, "bridgevm.app-readiness.v1")
        XCTAssertEqual(object["runtimeState"] as? String, "unobserved")
        XCTAssertEqual(object["launchReady"] as? Bool, false)
        XCTAssertNil(object["releaseReady"])
        XCTAssertNil(object["raw_config"])
        // Text says what blocks the start in a sentence; the issue code stays in the JSON above.
        let text = NativeCLI.render(result)
        let disk = try XCTUnwrap(result.launchBlockers.first { $0.code == "target-disk-missing" })
        XCTAssertTrue(text.contains("Can’t start: " + disk.summary), text)
        XCTAssertTrue(text.contains("after reconnecting the drive"), text)
        XCTAssertFalse(text.contains("backup copy"), text)
        XCTAssertFalse(text.contains("target-disk-missing"), text)
        XCTAssertTrue(text.contains("Product release gate [secure-boot-live-receipt]"))
    }

    func testReadinessReportsSavedMemoryWithoutClaimingItCanResume() throws {
        let (root, config) = try fixture()
        let file = HvfSuspend.stateURL(bundlePath: config.bundlePath)
        func observation() throws -> Bool? {
            let value = try NativeCLIReadiness.snapshot(rootURL: root, id: config.slug, repoRoot: root)
            XCTAssertFalse(value.launchReady, "The test bundle lacks a disk and firmware.")
            let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? NSDictionary
            return json?["suspendStatePresent"] as? Bool
        }
        XCTAssertNil(try observation(), "The bundle is unavailable.")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        XCTAssertEqual(try observation(), false)
        try Data("unverified memory".utf8).write(to: file)
        let before = try contents(root)
        XCTAssertEqual(try observation(), true)
        XCTAssertEqual(try contents(root), before)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: root.appendingPathComponent(config.slug + "/vm.json"))
        XCTAssertNil(try observation())
    }

    func testPendingInstallationIsBlockedBeforeInstalledEngineChecks() throws {
        let (root, config) = try fixture(pending: true)
        // The drive holding the unfinished VM is away.
        let away = try NativeCLIReadiness.snapshot(rootURL: root, id: config.slug, repoRoot: root)
        XCTAssertTrue(NativeCLI.render(away).contains("Reconnect its drive"))
        XCTAssertFalse(NativeCLI.render(away).contains("New VM"))
        try FileManager.default.createDirectory(atPath: config.bundlePath, withIntermediateDirectories: true)
        let before = try contents(root)
        let result = try NativeCLIReadiness.snapshot(rootURL: root, id: config.slug, repoRoot: root)
        XCTAssertFalse(result.launchReady)
        XCTAssertFalse(result.engineChecksPerformed)
        XCTAssertEqual(result.launchBlockers.map(\.code), ["installation-pending"])
        let text = NativeCLI.render(result)
        XCTAssertTrue(text.contains("checks were not evaluated"))
        XCTAssertTrue(text.contains("follow the setup instructions"))
        XCTAssertTrue(text.contains("If BridgeVM says setup drivers are missing, choose New VM"))
        XCTAssertEqual(try contents(root), before)
    }

    func testInterruptedSaveNeedsTheInstalledMarkerAndStaysBlockedWithoutWrites() throws {
        let (root, config) = try fixture(pending: true)
        let files = HvfWindowsInstallFiles(bundlePath: config.bundlePath)
        try FileManager.default.createDirectory(at: files.staging, withIntermediateDirectories: true)
        // Inventory notices a dangling entry, but it isn’t an installed marker.
        try FileManager.default.createSymbolicLink(at: files.installed, withDestinationURL: root.appendingPathComponent("missing"))
        let pending = try NativeCLIReadiness.snapshot(rootURL: root, id: config.slug, repoRoot: root)
        XCTAssertEqual(pending.recoveryObservations, ["install-finalization-record-present-or-unreadable"])
        XCTAssertEqual(pending.launchBlockers.first?.summary, HvfWindowsInstallRequest.unfinished)

        try FileManager.default.removeItem(at: files.installed)
        try Data().write(to: files.installed)
        let missing = try NativeCLIReadiness.snapshot(rootURL: root, id: config.slug, repoRoot: root)
        let guidance = try XCTUnwrap(missing.launchBlockers.first?.summary)
        XCTAssertTrue(guidance.contains("Check Again"), guidance)
        XCTAssertFalse(guidance.contains("Finish Saving"), guidance)
        XCTAssertTrue(HvfWindowsInstallRequest(isoPath: files.iso.path, diskGiB: 64).save(bundlePath: config.bundlePath))
        let before = try contents(root)
        let result = try NativeCLIReadiness.snapshot(rootURL: root, id: config.slug, repoRoot: root)
        XCTAssertFalse(result.launchReady)
        XCTAssertFalse(result.engineChecksPerformed)
        XCTAssertEqual(result.runtimeState, "unobserved")
        XCTAssertEqual(result.launchBlockers.map(\.code), ["installation-pending"])
        let text = NativeCLI.render(result)
        XCTAssertTrue(text.contains("Windows is installed"), text)
        XCTAssertTrue(text.contains("Finish Saving"), text)
        XCTAssertFalse(text.contains("New VM"), text)
        XCTAssertEqual(try contents(root), before)
    }

    func testOtherAndUnknownRawBackendsAreExplicitlyUnsupported() throws {
        for backend in ["fast-vz", "qemu-compat", "future-hvf", "HVF-ENGINE"] {
            let (root, config) = try fixture(backend: backend)
            let before = try contents(root)
            let result = try NativeCLIReadiness.snapshot(rootURL: root, id: config.slug, repoRoot: root)
            XCTAssertEqual(result.backendKind, backend)
            XCTAssertFalse(result.launchReady)
            XCTAssertFalse(result.engineChecksPerformed)
            XCTAssertEqual(result.launchBlockers.map(\.code), ["unsupported-backend"])
            XCTAssertEqual(try contents(root), before)
        }
    }

    func testRelocationBlocksWhileFinalizationPresenceRemainsUnexaminedAndUnmodified() throws {
        let (root, config) = try fixture()
        let marker = root.appendingPathComponent(config.slug).appendingPathComponent(".relocation-pending.json")
        try Data("unexamined relocation record".utf8).write(to: marker)
        let files = HvfWindowsInstallFiles(bundlePath: config.bundlePath)
        try FileManager.default.createDirectory(at: files.staging, withIntermediateDirectories: true)
        try Data().write(to: files.installed)
        let before = try contents(root)
        let result = try NativeCLIReadiness.snapshot(rootURL: root, id: config.slug, repoRoot: root)
        XCTAssertFalse(result.launchReady)
        XCTAssertTrue(result.launchBlockers.contains { $0.code == "relocation-pending" })
        XCTAssertEqual(result.recoveryObservations, ["relocation-record-present-or-unreadable",
                                                     "install-finalization-record-present-or-unreadable"])
        XCTAssertFalse(result.launchBlockers.contains { $0.code.contains("finalization") })
        XCTAssertEqual(try contents(root), before)
    }

    func testMissingConfigurationAndUnsafeIDFailWithoutCreatingAnything() throws {
        let (root, _) = try fixture()
        let before = try contents(root)
        XCTAssertThrowsError(try NativeCLIReadiness.snapshot(rootURL: root, id: "missing", repoRoot: root))
        XCTAssertThrowsError(try NativeCLIReadiness.snapshot(rootURL: root, id: "../vm", repoRoot: root))
        XCTAssertThrowsError(try NativeCLIReadiness.snapshot(rootURL: root.appendingPathComponent("missing"),
                                                          id: "vm", repoRoot: root))
        XCTAssertEqual(try contents(root), before)
    }
}
