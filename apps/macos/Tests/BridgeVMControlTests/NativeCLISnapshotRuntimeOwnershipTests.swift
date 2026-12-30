import Foundation
import XCTest
@testable import BridgeVMControl

/// Drives the real snapshot helper while the media writer locks are held the
/// way an owned runtime holds them before its first guest generation and
/// between reboots, when no generation holds the pair lease.
final class NativeCLISnapshotRuntimeOwnershipTests: XCTestCase {
    func testPoweredOffOperationsRefuseWhileARuntimeHoldsTheMedia() throws {
        let fixture = try Fixture()
        addTeardownBlock { fixture.remove() }
        // Restore before any snapshot said "the verified powered-off snapshot is unavailable".
        XCTAssertEqual(fixture.run(.restore).unavailableReason, HvfWindowsSnapshotModel.noSnapshot)
        let baseline = fixture.run(.create)
        XCTAssertTrue(baseline.complete, baseline.unavailableReason ?? "")
        let manifest = fixture.snapshot.appendingPathComponent("manifest.json")
        let snapshot = try Data(contentsOf: manifest)
        try Data(repeating: 1, count: 64).write(to: fixture.disk)

        let locks = try [fixture.disk, fixture.vars].map(RuntimeWriterLock.init)
        let export = fixture.root.appendingPathComponent("exports/out.snapshot", isDirectory: true)
        for result in [fixture.run(.restore), fixture.run(.create), fixture.export(to: export)] {
            let detail = result.detail ?? ""
            XCTAssertFalse(result.complete, "\(result.command) admitted under a runtime")
            XCTAssertNil(result.snapshotPath)
            // The app's sentence, not the helper's lock text with a runner's command line and pid.
            let action = result.command == "restore" ? "restoring the snapshot" : "creating a snapshot"
            XCTAssertEqual(result.unavailableReason, "Shut down the VM and wait for other operations to finish before \(action).")
            XCTAssertFalse(result.text.contains("hvf-runner"), result.text)
            XCTAssertTrue(detail.contains("media is in use by a running VM"), detail)
            XCTAssertTrue(detail.contains("hvf-runner --owned-runtime-stdio"), detail)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: export.path))
        XCTAssertEqual(try Data(contentsOf: manifest), snapshot)

        locks.forEach { $0.release() }
        let restored = fixture.run(.restore)
        XCTAssertTrue(restored.complete, restored.unavailableReason ?? "")
    }

    func testListFindsRecoverableSnapshotsAfterTheCurrentPairIsLost() throws {
        let f = try Fixture(); defer { f.remove() }
        let saved = try XCTUnwrap(f.run(.create).snapshotID)
        let files = FileManager.default
        try files.removeItem(at: f.disk)
        try files.removeItem(at: f.vars)
        let list = NativeCLISnapshotList(rootURL: f.library, id: f.id)
        XCTAssertTrue(list.complete, list.text)
        XCTAssertEqual(list.snapshots.map(\.id), [saved])
        let id = try XCTUnwrap(list.snapshots.first?.id)
        XCTAssertTrue(NativeCLISnapshot.verify(rootURL: f.library, id: f.id, snapshotID: id, repoRoot: f.repo).complete)
        let output = f.root.appendingPathComponent("recovered")
        let export = NativeCLISnapshotExport.run(rootURL: f.library, options: .init(id: f.id, output: output, snapshotID: id), repoRoot: f.repo)
        XCTAssertTrue(export.complete, export.text)
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("disk.raw")), Data(repeating: 7, count: 64))
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("vars.fd")), Data(repeating: 9, count: 4))
        XCTAssertFalse(f.run(.create).complete)
        XCTAssertFalse(f.export(to: f.root.appendingPathComponent("current")).complete)
        XCTAssertFalse(files.fileExists(atPath: f.disk.path))
        XCTAssertFalse(files.fileExists(atPath: f.vars.path))
    }

    func testADamagedSavedSessionLeavesTheCurrentDiskAndBootSettingsInPlace() throws {
        let f = try Fixture(); defer { f.remove() }
        XCTAssertTrue(f.run(.create).complete)
        try Data("BVMSUSP2".utf8).write(to: HvfLiveSnapshot.stateFile(f.snapshot))
        let work = Data(repeating: 3, count: 64), boot = Data([1, 2, 3, 4])
        try work.write(to: f.disk)
        try boot.write(to: f.vars)
        let result = f.run(.restore)
        XCTAssertFalse(result.complete)
        XCTAssertTrue(result.text.contains("saved session"), result.text)
        // A restore can select a different pair while keeping the original paths.
        let output = f.root.appendingPathComponent("export/current")
        guard f.export(to: output).complete else { return XCTFail("The current pair must still be usable") }
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("disk.raw")), work)
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("vars.fd")), boot)
    }

    func testVerifyReadsTheSelectedSnapshotWithoutRestoringOrLockingTheCurrentDisk() throws {
        let f = try Fixture(); defer { f.remove() }
        let id = try XCTUnwrap(f.run(.create).snapshotID)
        let older = f.snapshot
        let current = Data(repeating: 3, count: 64)
        try current.write(to: f.disk)
        let newer = try XCTUnwrap(f.run(.create).snapshotID)
        let lock = try RuntimeWriterLock(f.disk); defer { lock.release() }
        func verify(_ selected: String) -> NativeCLISnapshotResult {
            NativeCLISnapshot.verify(rootURL: f.library, id: f.id, snapshotID: selected, repoRoot: f.repo)
        }
        let args = ["snapshot-verify", f.id]
        XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: args))
        XCTAssertEqual(try NativeCLIOptions.parse(arguments: args + ["--snapshot", id]).command,
                       .snapshotVerify(f.id, snapshot: id))
        XCTAssertEqual(verify(id).snapshotID, id)
        // A valid disk must not hide damage to a live snapshot's saved session.
        let state = older.appendingPathExtension("state")
        try Data([42]).write(to: state)
        let damaged = verify(id)
        XCTAssertFalse(damaged.complete)
        XCTAssertTrue(damaged.text.contains("saved session"), damaged.text)
        try FileManager.default.removeItem(at: state)
        // Same length, different bytes: a list or a size check would miss this.
        try Data(repeating: 1, count: 4).write(to: older.appendingPathComponent("vars.fd"))
        let failed = verify(id)
        XCTAssertFalse(failed.complete)
        XCTAssertTrue(failed.text.contains("vars.fd"), failed.text)
        XCTAssertFalse(verify("missing").complete)
        XCTAssertTrue(verify(newer).complete)
        XCTAssertEqual(try Data(contentsOf: f.disk), current)
        XCTAssertEqual(try Data(contentsOf: f.vars), Data(repeating: 9, count: 4))
    }

    func testExportAnOlderSavedPairWhileRunningOrSuspendedNeverFallsBackToTheCurrentDisk() throws {
        let f = try Fixture(); defer { f.remove() }
        let old = try XCTUnwrap(f.run(.create).snapshotID)
        let saved = f.snapshot
        let memory = saved.appendingPathExtension("state")
        try Data([7]).write(to: memory)
        let live = Data(repeating: 3, count: 64)
        try live.write(to: f.disk)
        try Data([1, 2, 3, 4]).write(to: f.vars)
        XCTAssertTrue(f.run(.create).complete)
        let output = f.root.appendingPathComponent("external/backup", isDirectory: true)
        func export(_ id: String, to destination: URL) throws -> NativeCLISnapshotResult {
            let args = ["snapshot-export", f.id, destination.path, "--snapshot", id, "--json"]
            guard case .snapshotExport(let options) = try NativeCLIOptions.parse(arguments: args).command else {
                throw CocoaError(.fileReadUnknown)
            }
            return NativeCLISnapshotExport.run(rootURL: f.library, options: options, repoRoot: f.repo)
        }
        let locks = try [f.disk, f.vars].map(RuntimeWriterLock.init)
        defer { locks.forEach { $0.release() } }
        XCTAssertFalse(try export("missing", to: output).complete)
        XCTAssertFalse(try export(old, to: saved).complete)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        let copied = try export(old, to: output)
        XCTAssertTrue(copied.complete, copied.unavailableReason ?? "")
        XCTAssertEqual(copied.snapshotID, old)
        XCTAssertEqual(copied.snapshotPath, output.path)
        XCTAssertTrue(copied.warning?.contains("memory") == true)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path).sorted(), ["disk.raw", "manifest.json", "vars.fd"])
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("disk.raw")), Data(repeating: 7, count: 64))
        let vars = output.appendingPathComponent("vars.fd")
        XCTAssertEqual(try Data(contentsOf: vars), Data(repeating: 9, count: 4))
        locks.forEach { $0.release() }
        let suspended = f.vars.deletingLastPathComponent().appendingPathComponent("suspend.state")
        try Data([42]).write(to: suspended)
        XCTAssertTrue(try export(old, to: f.root.appendingPathComponent("another")).complete)
        try Data([0, 0, 0, 0]).write(to: saved.appendingPathComponent("vars.fd"))
        let refused = try export(old, to: output)
        XCTAssertFalse(refused.complete)
        XCTAssertTrue(refused.unavailableReason?.contains("saved snapshot failed verification") == true, refused.text)
        XCTAssertEqual(try Data(contentsOf: vars), Data(repeating: 9, count: 4))
        XCTAssertEqual(try Data(contentsOf: suspended), Data([42]))
        XCTAssertEqual(try Data(contentsOf: memory), Data([7]))
        XCTAssertEqual(try Data(contentsOf: f.disk), live)
        XCTAssertEqual(try Data(contentsOf: f.vars), Data([1, 2, 3, 4]))
    }

    func testDiscardModeWarnsBeforeRecommendingShutdown() throws {
        let fixture = try Fixture(rollback: true)
        defer { fixture.remove() }
        XCTAssertTrue(fixture.run(.create).complete)
        let lock = try RuntimeWriterLock(fixture.disk)
        defer { lock.release() }
        let export = fixture.root.appendingPathComponent("backup")
        for result in [fixture.run(.restore), fixture.run(.create), fixture.export(to: export)] {
            XCTAssertFalse(result.complete)
            let reason = try XCTUnwrap(result.unavailableReason)
            XCTAssertTrue(reason.hasPrefix("Shutdown discards"), reason)
            XCTAssertTrue(reason.contains("outside the VM"))
            XCTAssertFalse(result.text.contains("hvf-runner"))
        }
        lock.release()
        let suspended = fixture.vars.deletingLastPathComponent().appendingPathComponent("suspend.state")
        try Data([1]).write(to: suspended)
        let reason = try XCTUnwrap(fixture.run(.create).unavailableReason)
        XCTAssertTrue(reason.contains("suspended") && reason.contains("Start it and copy important files outside the VM"), reason)
        XCTAssertTrue(FileManager.default.fileExists(atPath: suspended.path))
    }

    /// The runtime's lease: flock(LOCK_EX) on `<image>.bridgevm-writer.lock`.
    private final class RuntimeWriterLock {
        private var descriptor: Int32

        init(_ image: URL) throws {
            descriptor = open(image.path + ".bridgevm-writer.lock", O_RDWR | O_CREAT, 0o600)
            guard descriptor >= 0 else { throw POSIXError(.EIO) }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                close(descriptor)
                throw POSIXError(.EWOULDBLOCK)
            }
            let holder = Data("hvf-runner --owned-runtime-stdio (pid \(getpid()))\n".utf8)
            _ = holder.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        }

        func release() {
            if descriptor >= 0 { close(descriptor) }
            descriptor = -1
        }

        deinit { release() }
    }

    private final class Fixture {
        let root: URL
        let library: URL
        let repo: URL
        let disk: URL
        let vars: URL
        var snapshot: URL {
            HvfWindowsSnapshotStore.list(bundle: disk.deletingLastPathComponent().deletingLastPathComponent()).first!.url
        }
        let id = "runtime-owned-vm"

        init(rollback: Bool = false) throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("native-cli-runtime-owned-" + UUID().uuidString)
            library = root.appendingPathComponent("library", isDirectory: true)
            repo = root.appendingPathComponent("repo", isDirectory: true)
            let entry = library.appendingPathComponent(id, isDirectory: true)
            let bundle = entry.appendingPathComponent("bundle.vmbridge", isDirectory: true)
            disk = bundle.appendingPathComponent("disks/hvf-target.raw")
            vars = bundle.appendingPathComponent("metadata/hvf-vars.fd")
            let helper = repo.appendingPathComponent("target/release/examples/snapshot_pair_cli")
            for directory in [disk.deletingLastPathComponent(), vars.deletingLastPathComponent(), helper.deletingLastPathComponent()] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            try Data(repeating: 7, count: 64).write(to: disk)
            try Data(repeating: 9, count: 4).write(to: vars)
            // A copy, not a link: the plan refuses a helper that is not canonical.
            try FileManager.default.copyItem(at: HvfMediaImportTestSupport.helper, to: helper)
            var config = VMConfig(
                id: id, name: "Runtime VM", displayName: "Runtime VM", backendKind: "hvf-engine",
                bootMode: "windows-hvf", bundlePath: bundle.path, runnerPath: "", launchSpecPath: "",
                handoffPath: "", sshKeyPath: "", sshUser: "", leasesPath: "", guestName: "Windows",
                displayWidth: 1280, displayHeight: 800, installPending: false, memMiB: 6144,
                cpuCount: 4, experimental3DAllowed: false
            )
            if rollback { config.rollbackEnabled = true }
            try JSONEncoder().encode(config).write(to: entry.appendingPathComponent("vm.json"))
        }

        func run(_ operation: HvfWindowsSnapshotCommand.Operation) -> NativeCLISnapshotResult {
            NativeCLISnapshot.run(rootURL: library, id: id, operation: operation, repoRoot: repo)
        }

        func export(to output: URL) -> NativeCLISnapshotResult {
            NativeCLISnapshotExport.run(rootURL: library, options: .init(id: id, output: output), repoRoot: repo)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }
}
