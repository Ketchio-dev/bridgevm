import XCTest
@testable import BridgeVMControl

final class HvfWindowsSnapshotCommandTests: XCTestCase {
    func testPlanUsesOnlyManagedPairAndBundledHelper() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let plan = try HvfWindowsSnapshotCommand.plan(
            config: fixture.config, repoRoot: fixture.repo, operation: .create)
        XCTAssertEqual(plan.snapshot.deletingLastPathComponent(), HvfWindowsSnapshotStore.directory(bundle: fixture.bundle))
        XCTAssertNotEqual(plan.snapshot.lastPathComponent, "latest.snapshot")
        XCTAssertEqual(plan.vmID, "test-vm")
        XCTAssertEqual(try plan.arguments(for: .create),
                       ["create", plan.disk.path, plan.vars.path, plan.snapshot.path, plan.vmID])
        XCTAssertEqual(try plan.arguments(for: .restore).first, "restore")
    }

    func testRestoreRequiresExistingSnapshotDirectory() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        XCTAssertThrowsError(try HvfWindowsSnapshotCommand.plan(
            config: fixture.config, repoRoot: fixture.repo, operation: .restore))
        let snapshot = fixture.bundle.appendingPathComponent("metadata/snapshots/latest.snapshot")
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        XCTAssertNoThrow(try HvfWindowsSnapshotCommand.plan(
            config: fixture.config, repoRoot: fixture.repo, operation: .restore, target: snapshot))
    }

    func testRestoreAfterDisconnectingTheDriveNamesTheMissingFiles() throws {
        let fixture = try makeFixture()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: fixture.root) }
        let snapshot = fixture.bundle.appendingPathComponent("metadata/snapshots/latest.snapshot")
        try fm.createDirectory(at: snapshot, withIntermediateDirectories: true)
        let offline = fixture.root.appendingPathComponent("offline")
        try fm.moveItem(at: fixture.bundle, to: offline)
        XCTAssertThrowsError(try HvfWindowsSnapshotCommand.plan(config: fixture.config, repoRoot: fixture.repo,
            operation: .restore, target: snapshot)) { error in
            XCTAssertTrue(HvfWindowsSnapshotModel.message(for: error, operation: .restore).contains("Reconnect"),
                          HvfWindowsSnapshotModel.message(for: error, operation: .restore))
        }
        try fm.moveItem(at: offline, to: fixture.bundle)
        XCTAssertEqual(try HvfWindowsSnapshotCommand.plan(config: fixture.config, repoRoot: fixture.repo,
            operation: .restore, target: snapshot).snapshot.path, snapshot.path)
    }

    func testPlanRejectsMediaOutsideBundleAndSymlinkedHelper() throws {
        var fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        fixture.config.uefiVarsPath = fixture.root.appendingPathComponent("other-vars.fd").path
        try Data(count: 4).write(to: URL(fileURLWithPath: fixture.config.uefiVarsPath))
        XCTAssertThrowsError(try HvfWindowsSnapshotCommand.plan(
            config: fixture.config, repoRoot: fixture.repo, operation: .create))

        fixture = try makeFixture(in: fixture.root.appendingPathComponent("second"))
        let helper = fixture.repo.appendingPathComponent("target/release/examples/snapshot_pair_cli")
        try FileManager.default.removeItem(at: helper)
        try FileManager.default.createSymbolicLink(atPath: helper.path, withDestinationPath: "/bin/true")
        XCTAssertThrowsError(try HvfWindowsSnapshotCommand.plan(
            config: fixture.config, repoRoot: fixture.repo, operation: .create))
    }


    /// Each refusal before the helper runs keeps its English for the CLI and gives an actionable explanation on the card.
    func testPlanRefusalsExplainTheRecoveryOnTheCard() throws {
        var fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        func refusal(_ operation: HvfWindowsSnapshotCommand.Operation) -> String {
            do {
                _ = try HvfWindowsSnapshotCommand.plan(config: fixture.config, repoRoot: fixture.repo, operation: operation)
                XCTFail("the plan was refused")
                return ""
            } catch {
                XCTAssertFalse(error.localizedDescription.isEmpty)
                return HvfWindowsSnapshotModel.message(for: error, operation: operation)
            }
        }
        XCTAssertEqual(refusal(.restore), "Create a snapshot before trying to restore one.")

        let folder = fixture.bundle.appendingPathComponent("metadata/snapshots")
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: fixture.root)
        XCTAssertEqual(refusal(.create), "This VM’s “snapshots” folder, or a snapshot in it, was replaced by a file or link. Restore it as a normal folder, then try creating a snapshot again.")
        try FileManager.default.removeItem(at: folder)

        let helper = fixture.repo.appendingPathComponent("target/release/examples/snapshot_pair_cli")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: helper.path)
        XCTAssertEqual(refusal(.create), "Reinstall BridgeVM to restore a missing app component, then try creating a snapshot again.")

        let libraryOnly = "Open the VM from the BridgeVM library to use snapshots."
        fixture.config.vtpmKeyID = nil
        XCTAssertEqual(refusal(.create), libraryOnly)
        fixture.config.targetDiskPath = fixture.root.appendingPathComponent("elsewhere.raw").path
        XCTAssertEqual(refusal(.restore), libraryOnly)
    }

    /// The CLI can delete a snapshot while the disk helper runs. A later copy of the
    /// same name must never supply the saved session for the already-restored disk.
    func testARestoreWhoseMemoryDisappearsOrChangesMeanwhileSaysSo() throws {
        let lost = HvfLiveSnapshot.memoryLost
        for (change, expected) in [("", nil), ("rm \"$2.state\"", lost), ("rm \"$2.tpm\"", lost),
                                   ("printf other! > new && mv new \"$2.state\"", lost),
                                   ("printf late > new && mv new \"$2.tpm\"", lost)] {
            let fixture = try makeFixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let snapshot = HvfWindowsSnapshotStore.directory(bundle: fixture.bundle).appendingPathComponent("latest.snapshot")
            let vtpm = HvfLiveSnapshot.savedTPM(bundle: fixture.bundle).deletingLastPathComponent()
            for folder in [snapshot, vtpm] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            try Data("memory".utf8).write(to: HvfLiveSnapshot.stateFile(snapshot))
            try Data("pcrs".utf8).write(to: HvfLiveSnapshot.tpmFile(snapshot))
            let plan = try HvfWindowsSnapshotCommand.plan(config: fixture.config, repoRoot: fixture.repo,
                                                          operation: .restore, target: snapshot)
            try Data("#!/bin/sh\n[ \"$1\" = restore ] || exit 0\ncd \"$(dirname \"$2\")\" || exit 1\n\(change)\n".utf8).write(to: plan.executable)
            XCTAssertEqual(try HvfWindowsSnapshotCommand.restore(plan: plan, arguments: plan.arguments(for: .restore)), expected, change)
            XCTAssertEqual(HvfSuspend.isSuspended(bundlePath: fixture.bundle.path), expected == nil, change)
        }
    }

    private struct Fixture {
        let root: URL
        let repo: URL
        let bundle: URL
        var config: HvfEngineConfig
    }

    private func makeFixture(in suppliedRoot: URL? = nil) throws -> Fixture {
        let root = suppliedRoot ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("bridgevm-snapshot-command-\(UUID())", isDirectory: true)
        let repo = root.appendingPathComponent("repo", isDirectory: true)
        let bundle = root.appendingPathComponent("test-vm/bundle.vmbridge", isDirectory: true)
        let disk = bundle.appendingPathComponent("disks/hvf-target.raw")
        let vars = bundle.appendingPathComponent("metadata/hvf-vars.fd")
        let helper = repo.appendingPathComponent("target/release/examples/snapshot_pair_cli")
        try FileManager.default.createDirectory(at: disk.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: vars.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: 64).write(to: disk)
        try Data(count: 4).write(to: vars)
        XCTAssertTrue(FileManager.default.createFile(atPath: helper.path, contents: Data("#!/bin/sh\nprintf 'disk_bytes 128\\nvars_bytes 16\\n'\n".utf8)))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        let config = HvfEngineConfig(
            targetDiskPath: disk.path, uefiVarsPath: vars.path,
            evidenceDir: bundle.appendingPathComponent("logs/hvf").path,
            watchdogMs: nil, ramMiB: 6144, smpCpus: 4,
            clipboardSync: true, shareHostDir: nil, shareGuestDir: nil,
            virtioNet: true, virtioGpu3d: false, nvmeBufferedIO: false,
            ctlFilePath: bundle.appendingPathComponent("metadata/hvf.ctl").path,
            vtpmStateDir: bundle.appendingPathComponent("metadata/vtpm").path,
            vtpmKeyID: "test-vm")
        return Fixture(root: root, repo: repo, bundle: bundle, config: config)
    }
}
