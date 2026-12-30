import Foundation
import XCTest
@testable import BridgeVMControl

final class NativeCLISnapshotTests: XCTestCase {
    func testOptionsAcceptOnlyExactSnapshotCommandAndCanonicalID() throws {
        XCTAssertEqual(
            try NativeCLIOptions.parse(arguments: ["snapshot-create", "개발-vm"]).command,
            .snapshotCreate("개발-vm")
        )
        XCTAssertEqual(
            try NativeCLIOptions.parse(arguments: ["snapshot-restore", "개발-vm"]).command,
            .snapshotRestore("개발-vm")
        )
        XCTAssertEqual(try NativeCLIOptions.parse(arguments: ["snapshot-list", "개발-vm", "--json"]).command,
                       .snapshotList("개발-vm"))
        for verb in ["snapshot-list", "snapshot-create", "snapshot-restore"] {
            XCTAssertTrue(try NativeCLIOptions.parse(arguments: [verb, "--help"]).showHelp)
            for arguments in [
                [verb],
                [verb, "../vm"],
                [verb, "vm", "extra"],
                [verb, "vm", "--disk", "/secret.raw"],
            ] {
                XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: arguments))
            }
        }
    }

    func testRejectsMissingRepeatedAndMisplacedSnapshotTitles() {
        let create = ["snapshot-create", "개발-vm"]
        for invalid in [create + ["--name"], create + ["--name", "--json"],
                        create + ["--name", "one", "--name", "two"], create + ["--snapshot", "id"],
                        ["snapshot-restore", "vm", "--name", "title"], ["snapshot-list", "vm", "--name", "title"],
                        ["snapshot-export", "vm", "/out", "--name", "title"]] {
            XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: invalid), "\(invalid)")
        }
    }

    func testNamedCreateLabelsAndReportsTheHelpersSnapshotNotTheNewest() throws {
        let f = try Fixture()
        defer { f.remove() }
        let newer = f.vars.deletingLastPathComponent().appendingPathComponent("snapshots/20991231-235959.snapshot")
        try FileManager.default.createDirectory(at: newer, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: newer.appendingPathComponent("manifest.json"))

        let parsed = try NativeCLIOptions.parse(arguments: ["snapshot-create", f.id, "--name", "  업데이트 전 / 작업  ", "--json"])
        guard case let .snapshotCreate(vm, name) = parsed.command else { return XCTFail("Expected create") }
        let result = NativeCLISnapshot.run(rootURL: f.library, id: vm, operation: .create, name: name, repoRoot: f.repo)
        XCTAssertTrue(result.complete, result.text)
        XCTAssertNil(result.warning)
        let path = try XCTUnwrap(f.invocations().first?[3])
        let id = URL(fileURLWithPath: path).lastPathComponent
        XCTAssertEqual(result.snapshotPath, path)
        XCTAssertEqual(result.snapshotID, id)
        XCTAssertNotNil(HvfWindowsSnapshotStore.timestamp(id))
        let entries = NativeCLISnapshotList(rootURL: f.library, id: vm).snapshots
        XCTAssertEqual(entries.map(\.id), [newer.lastPathComponent, id])
        XCTAssertEqual(entries.map(\.name), [nil, "업데이트 전 / 작업"])
    }

    func testNameWriteFailureWarnsWithoutFailingTheSnapshot() throws {
        let f = try Fixture(afterCreate: #"mkdir "$4.name""#)
        defer { f.remove() }
        let result = NativeCLISnapshot.run(rootURL: f.library, id: f.id, operation: .create, name: "Work", repoRoot: f.repo)
        XCTAssertTrue(result.complete, result.text)
        XCTAssertEqual(result.exitStatus, 0)
        let warning = try XCTUnwrap(result.warning)
        XCTAssertTrue(result.text.contains("Warning: " + warning))
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as? NSDictionary
        XCTAssertEqual(json?["warning"] as? String, warning)
        XCTAssertEqual(json?["snapshotID"] as? String, f.snapshot.lastPathComponent)
        XCTAssertNil(NativeCLISnapshotList(rootURL: f.library, id: f.id).snapshots.first?.name)
    }

    func testRenameChangesOnlyTheSelectedLabelWithoutRunningTheHelper() throws {
        let f = try Fixture()
        defer { f.remove() }
        let folder = f.vars.deletingLastPathComponent().appendingPathComponent("snapshots")
        let older = "20261112-100000.snapshot", newer = "20261112-110000.snapshot"
        for id in [older, newer] {
            let url = folder.appendingPathComponent(id)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: url.appendingPathComponent("manifest.json"))
            try Data("작업".utf8).write(to: HvfWindowsSnapshotStore.nameFile(url))
        }
        let args = ["snapshot-rename", f.id, "--library", f.library.path]
        XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: args + ["--name", "New"]))
        XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: args + ["--snapshot", older]))
        func rename(_ id: String, _ name: String) throws -> Int32 {
            let options = try NativeCLIOptions.parse(arguments: args + ["--name", name, "--snapshot", id, "--json"])
            return try NativeCLI.execute(options)
        }
        func names() -> [String?] { NativeCLISnapshotList(rootURL: f.library, id: f.id).snapshots.map(\.name) }
        XCTAssertEqual(try rename(older, "  업데이트 / 전  "), 0)
        XCTAssertEqual(names(), ["작업", "업데이트 / 전"])
        XCTAssertEqual(try rename("작업", "Wrong"), 1)
        XCTAssertEqual(try rename("../" + newer, "Wrong"), 1)
        XCTAssertEqual(try rename(older, ""), 0)
        XCTAssertEqual(names(), ["작업", nil])
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.log.path))
    }

    func testRestoreSelectsTheListedIDNotItsNameOrANewerSnapshot() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let folder = fixture.vars.deletingLastPathComponent().appendingPathComponent("snapshots")
        let older = "20261112-100000.snapshot", newer = "20261112-110000.snapshot"
        for id in [older, newer] {
            let url = folder.appendingPathComponent(id)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: url.appendingPathComponent("manifest.json"))
            try Data("작업 중".utf8).write(to: HvfWindowsSnapshotStore.nameFile(url))
        }
        let args = ["snapshot-restore", fixture.id, "--snapshot"]
        XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: args))
        XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: args + [older, "--snapshot", newer]))
        let parsed = try NativeCLIOptions.parse(arguments: args + [older, "--json"])
        guard case let .snapshotRestore(vm, selected) = parsed.command else { return XCTFail("Expected restore") }
        func restore(_ id: String?) -> NativeCLISnapshotResult {
            NativeCLISnapshot.run(rootURL: fixture.library, id: vm, operation: .restore, snapshotID: id, repoRoot: fixture.repo)
        }
        XCTAssertEqual(restore(selected).snapshotPath, folder.appendingPathComponent(older).path)
        try FileManager.default.removeItem(at: folder.appendingPathComponent(older))
        for missing in [older, "작업 중", "../" + newer, ""] {
            let result = restore(missing)
            XCTAssertFalse(result.complete)
            XCTAssertTrue(result.text.contains("snapshot-list"))
        }
        XCTAssertEqual(restore(nil).snapshotPath, folder.appendingPathComponent(newer).path)
        XCTAssertEqual(try fixture.invocations().map { $0[1] }, [older, newer].map { folder.appendingPathComponent($0).path })
    }

    func testListReadsOnlyMetadataInStoreOrderWithoutCreatingFilesOrRunningTheHelper() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let directory = fixture.vars.deletingLastPathComponent().appendingPathComponent("snapshots")
        let files = FileManager.default
        func list() -> NativeCLISnapshotList { .init(rootURL: fixture.library, id: fixture.id) }
        let empty = list()
        XCTAssertTrue(empty.complete)
        XCTAssertTrue(empty.snapshots.isEmpty)
        XCTAssertFalse(files.fileExists(atPath: directory.path))

        let newest = directory.appendingPathComponent("20261112-120000.snapshot")
        let older = directory.appendingPathComponent("20261112-110000.snapshot")
        for url in [newest, older] {
            try files.createDirectory(at: url, withIntermediateDirectories: true)
            try Data("not a verified manifest".utf8).write(to: url.appendingPathComponent("manifest.json"))
        }
        try Data("private memory".utf8).write(to: HvfLiveSnapshot.stateFile(newest))
        try Data(" 업데이트 전 ".utf8).write(to: HvfWindowsSnapshotStore.nameFile(newest))
        try files.createSymbolicLink(at: HvfWindowsSnapshotStore.nameFile(older), withDestinationURL: fixture.vars)
        let result = list()
        XCTAssertTrue(result.complete)
        XCTAssertEqual(result.vmID, fixture.id)
        XCTAssertEqual(result.snapshots.map(\.id), [newest.lastPathComponent, older.lastPathComponent])
        XCTAssertEqual(result.snapshots.first?.date, "2026-11-12T12:00:00Z")
        XCTAssertEqual(result.snapshots.map(\.live), [true, false])
        XCTAssertEqual(result.snapshots.first?.name, "업데이트 전")
        XCTAssertNil(result.snapshots.last?.name)
        let json = try JSONEncoder().encode(result)
        let output = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        XCTAssertEqual(output["schema"] as? String, "bridgevm.app-snapshot-list.v1")
        XCTAssertEqual(output["scope"] as? String, "saved-snapshots")
        XCTAssertEqual(Set(output.keys), ["schema", "scope", "vmID", "complete", "snapshots"])
        let rows = try XCTUnwrap(output["snapshots"] as? [[String: Any]])
        XCTAssertEqual(rows.map { Set($0.keys) }, [["id", "date", "live", "name"], ["id", "date", "live"]])
        XCTAssertFalse(files.fileExists(atPath: fixture.log.path))
    }

    @MainActor
    func testLiveSnapshotShowsOnlySavedResourcesAndWarnsBeforeARestoreWithDifferentSettings() throws {
        let f = try Fixture(); defer { f.remove() }
        let bundle = f.vars.deletingLastPathComponent().deletingLastPathComponent()
        let snapshot = HvfWindowsSnapshotStore.directory(bundle: bundle).appendingPathComponent("20261112-120000.snapshot")
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: snapshot.appendingPathComponent("manifest.json"))
        let state = HvfLiveSnapshot.stateFile(snapshot)
        let ram: UInt64 = 2 << 30
        let shape = Data("cpus=3 ram=2147483648 battery=false data_disks=0 private-device-data".utf8)
        func le(_ value: UInt64) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        try (Data("BVMSUSP1".utf8) + le(ram) + le(UInt64(shape.count + 8))).write(to: state)
        let file = try FileHandle(forWritingTo: state); defer { try? file.close() }
        try file.seek(toOffset: 16384 + ram)
        try file.write(contentsOf: le(UInt64(shape.count)) + shape)
        let list = NativeCLISnapshotList(rootURL: f.library, id: f.id)
        XCTAssertEqual(list.snapshots.first?.savedCPUCount, 3)
        XCTAssertEqual(list.snapshots.first?.savedMemoryMiB, 2048)
        XCTAssertTrue(list.text.contains("3 CPUs, 2048 MiB"))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(list), as: UTF8.self).contains("private-device-data"))
        let saved = try XCTUnwrap(HvfWindowsSnapshotStore.list(bundle: bundle).first?.hardware)
        let vm = try NativeLibraryReader.readConfig(rootURL: f.library, id: f.id)
        var config = try XCTUnwrap(HvfEngineConfig.libraryVM(vm, rootURL: f.library))
        XCTAssertTrue(saved.differs(from: config))
        let model = HvfWindowsSnapshotModel()
        let prompt = try XCTUnwrap(model.confirmation(for: .restore, snapshotDate: .now, live: true, mismatch: saved) { _ in nil })
        XCTAssertTrue(prompt.message(hasDataDisks: false).contains("3 CPUs and 2 GB"))
        XCTAssertTrue(prompt.message(hasDataDisks: true).contains("data disks"))
        config.smpCpus = 3; config.ramMiB = 2048
        XCTAssertFalse(saved.differs(from: config))
        try file.seek(toOffset: 16)
        try file.write(contentsOf: le(8))
        try file.truncate(atOffset: 16384 + ram + 8)
        let damaged = NativeCLISnapshotList(rootURL: f.library, id: f.id)
        XCTAssertEqual(damaged.snapshots.first?.live, true)
        XCTAssertNil(damaged.snapshots.first?.savedCPUCount)

        // Packed RAM ends before its original length. Its offset comes from the header.
        let offset: UInt64 = 65_536
        try file.truncate(atOffset: 0)
        try file.seek(toOffset: 0)
        try file.write(contentsOf: Data("BVMSUSP2".utf8) + le(ram) + le(UInt64(shape.count + 8)) + le(offset))
        try file.seek(toOffset: offset)
        try file.write(contentsOf: le(UInt64(shape.count)) + shape)
        XCTAssertEqual(HvfSavedHardware.read(state)?.memoryMiB, 2048)
        try file.seek(toOffset: 24)
        try file.write(contentsOf: le(UInt64(Int64.max)))
        XCTAssertNil(HvfSavedHardware.read(state))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.log.path))
    }

    func testListDoesNotReportAnUnsafeOrUnreadableDirectoryAsEmpty() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let directory = fixture.vars.deletingLastPathComponent().appendingPathComponent("snapshots")
        try Data().write(to: directory)
        XCTAssertFalse(NativeCLISnapshotList(rootURL: fixture.library, id: fixture.id).complete)
        try FileManager.default.removeItem(at: directory)
        try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: fixture.root)
        XCTAssertFalse(NativeCLISnapshotList(rootURL: fixture.library, id: fixture.id).complete)
        try FileManager.default.removeItem(at: directory)
        try FileManager.default.removeItem(at: fixture.disk)
        XCTAssertFalse(NativeCLISnapshotList(rootURL: fixture.library, id: fixture.id).complete)
        let result = NativeCLISnapshot.run(rootURL: fixture.library, id: fixture.id, operation: .create, repoRoot: fixture.repo)
        XCTAssertFalse(result.complete)
        XCTAssertTrue(result.unavailableReason?.contains("system disk") == true, result.text)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.log.path))
    }

    func testCreateAndRestoreUseOnlySavedManagedPaths() throws {
        let fixture = try Fixture()
        addTeardownBlock { fixture.remove() }

        let created = NativeCLISnapshot.run(
            rootURL: fixture.library,
            id: fixture.id,
            operation: .create,
            repoRoot: fixture.repo
        )
        XCTAssertTrue(created.complete, created.unavailableReason ?? "")
        XCTAssertEqual(created.schema, "bridgevm.app-snapshot.v1")
        XCTAssertEqual(created.snapshotPath, fixture.snapshot.path)
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(created)) as? NSDictionary
        XCTAssertEqual(json?["snapshotID"] as? String, fixture.snapshot.lastPathComponent)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.snapshot.path))
        XCTAssertEqual(
            try fixture.invocations(),
            [
                ["create", fixture.disk.path, fixture.vars.path, fixture.snapshot.path, fixture.id],
            ]
        )

        // This app session already updated the Guest Tools, or skipped them; the snapshot's may be older.
        let marker = fixture.disk.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("metadata/agent-update.json")
        try Data(#"{"state":"ok"}"#.utf8).write(to: marker)
        let restored = NativeCLISnapshot.run(
            rootURL: fixture.library,
            id: fixture.id,
            operation: .restore,
            repoRoot: fixture.repo
        )
        XCTAssertTrue(restored.complete, restored.unavailableReason ?? ""); XCTAssertEqual(try fixture.invocations().count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "the restored Windows' Guest Tools are checked again")
        XCTAssertEqual(
            try fixture.invocations().last,
            ["restore", fixture.snapshot.path, fixture.disk.path, fixture.vars.path]
        )
        XCTAssertNil(restored.snapshotID)
        XCTAssertTrue(restored.text.contains("does not prove a guest boot"))
    }

    func testAnEmptyMemoryFileIsNotAResumableSnapshot() throws {
        let f = try Fixture()
        defer { f.remove() }
        XCTAssertTrue(NativeCLISnapshot.run(rootURL: f.library, id: f.id, operation: .create, repoRoot: f.repo).complete)
        let memory = HvfLiveSnapshot.stateFile(f.snapshot)
        try Data().write(to: memory)
        let list = NativeCLISnapshotList(rootURL: f.library, id: f.id)
        XCTAssertEqual(list.snapshots.first?.live, false)
        let restore = NativeCLISnapshot.run(rootURL: f.library, id: f.id, operation: .restore, repoRoot: f.repo)
        XCTAssertTrue(restore.complete, "Restoring the disk already succeeded")
        XCTAssertEqual(restore.warning, HvfLiveSnapshot.memoryLost)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.vars.deletingLastPathComponent().appendingPathComponent("suspend.state").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: memory.path))
    }

    func testAddedDataDiskWarnsOnlyWhenRestoringMemory() throws {
        let f = try Fixture()
        defer { f.remove() }
        let entry = f.library.appendingPathComponent(f.id).appendingPathComponent("vm.json")
        var config = try JSONDecoder().decode(VMConfig.self, from: Data(contentsOf: entry))
        config.dataDisks = ["data-1.raw"]
        try JSONEncoder().encode(config).write(to: entry)
        let disk = f.disk.deletingLastPathComponent().appendingPathComponent("data-1.raw")
        try Data([9]).write(to: disk)
        func run(_ operation: HvfWindowsSnapshotCommand.Operation) -> NativeCLISnapshotResult {
            NativeCLISnapshot.run(rootURL: f.library, id: f.id, operation: operation, repoRoot: f.repo)
        }
        XCTAssertTrue(run(.create).complete)
        let cold = run(.restore)
        XCTAssertTrue(cold.complete)
        XCTAssertNil(cold.warning)
        try Data([1]).write(to: HvfLiveSnapshot.stateFile(f.snapshot))
        let live = run(.restore)
        XCTAssertTrue(live.complete)
        XCTAssertTrue(live.warning?.contains("data disks attached") == true)
        XCTAssertEqual(try Data(contentsOf: disk), Data([9]))
    }

    func testRestoreReportsWhenTheDiskWasRestoredButMemoryWasNot() throws {
        try checkRestoreWarning(bootMode: "windows-hvf", expected: HvfLiveSnapshot.memoryLost)
    }

    func testLinuxRestoreWarningNamesLinuxInTextAndJSON() throws {
        try checkRestoreWarning(bootMode: HvfLinuxGuest.bootMode,
            expected: "The disk was restored, but not what Linux had open. The next start is like one after a power loss.")
    }

    private func checkRestoreWarning(bootMode: String, expected: String) throws {
        let fixture = try Fixture(bootMode: bootMode)
        defer { fixture.remove() }
        let created = NativeCLISnapshot.run(rootURL: fixture.library, id: fixture.id,
                                            operation: .create, repoRoot: fixture.repo)
        XCTAssertTrue(created.complete, created.unavailableReason ?? "")
        let snapshot = URL(fileURLWithPath: try XCTUnwrap(created.snapshotPath))
        try Data([1]).write(to: HvfLiveSnapshot.stateFile(snapshot))
        // A synthetic sidecar, but no destination TPM directory in this bundle.
        try Data([2]).write(to: HvfLiveSnapshot.tpmFile(snapshot))
        let result = NativeCLISnapshot.run(rootURL: fixture.library, id: fixture.id,
                                          operation: .restore, repoRoot: fixture.repo)
        XCTAssertTrue(result.complete, "The disk change is committed; don't suggest retrying it.")
        XCTAssertEqual(result.exitStatus, 0)
        XCTAssertTrue(result.text.contains(expected))
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as? NSDictionary
        XCTAssertEqual(json?["warning"] as? String, expected)
        XCTAssertNil(json?["unavailableReason"])
        XCTAssertEqual(try fixture.invocations().map { $0.first }, ["create", "verify-memory", "restore"])
    }

    func testPendingAndUnsupportedVMsRefuseBeforeHelperDispatch() throws {
        for (backend, pending) in [("hvf-engine", true), ("fast-vz", false)] {
            let fixture = try Fixture(backend: backend, pending: pending)
            addTeardownBlock { fixture.remove() }
            XCTAssertFalse(NativeCLISnapshotList(rootURL: fixture.library, id: fixture.id).complete)
            let result = NativeCLISnapshot.run(
                rootURL: fixture.library,
                id: fixture.id,
                operation: .create,
                repoRoot: fixture.repo
            )
            XCTAssertFalse(result.complete)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.log.path))
            XCTAssertNil(result.snapshotPath)
            XCTAssertNil(result.snapshotID)
        }
    }

    /// The app's note that this disk's Windows has Guest Tools (logs/hvf/guest-agent-seen) is about the disk:
    /// restoring one taken before they were installed kept it, so the Guest Tools drive was no longer attached
    /// and the VM window said to restart Windows, which can't help.
    func testRestoreForgetsThatTheReplacedWindowsHadGuestTools() throws {
        let fixture = try Fixture()
        addTeardownBlock { fixture.remove() }
        XCTAssertTrue(NativeCLISnapshot.run(rootURL: fixture.library, id: fixture.id,
                                            operation: .create, repoRoot: fixture.repo).complete)
        let bundle = fixture.disk.deletingLastPathComponent().deletingLastPathComponent()
        let seen = bundle.appendingPathComponent("logs/hvf/\(VMLibrary.agentSeenMarkerName)")
        try FileManager.default.createDirectory(at: seen.deletingLastPathComponent(), withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.createFile(atPath: seen.path, contents: nil))
        let restored = NativeCLISnapshot.run(rootURL: fixture.library, id: fixture.id,
                                             operation: .restore, repoRoot: fixture.repo)
        XCTAssertTrue(restored.complete, restored.unavailableReason ?? "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: seen.path),
                       "the restored Windows may predate Guest Tools: the next start attaches their drive")
    }

    private struct Fixture {
        let root: URL
        let library: URL
        let repo: URL
        let id = "개발-vm"
        let disk: URL
        let vars: URL
        var snapshot: URL {
            HvfWindowsSnapshotStore.list(bundle: disk.deletingLastPathComponent().deletingLastPathComponent()).first!.url
        }
        let log: URL

        init(backend: String = "hvf-engine", pending: Bool = false, bootMode: String = "windows-hvf", afterCreate: String = "") throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("native-cli-snapshot-" + UUID().uuidString)
            library = root.appendingPathComponent("library", isDirectory: true)
            repo = root.appendingPathComponent("repo", isDirectory: true)
            let entry = library.appendingPathComponent(id, isDirectory: true)
            let bundle = entry.appendingPathComponent("bundle.vmbridge", isDirectory: true)
            disk = bundle.appendingPathComponent("disks/hvf-target.raw")
            vars = bundle.appendingPathComponent("metadata/hvf-vars.fd")
            log = root.appendingPathComponent("helper-invocations.jsonl")
            let helper = repo.appendingPathComponent("target/release/examples/snapshot_pair_cli")
            try FileManager.default.createDirectory(
                at: disk.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try FileManager.default.createDirectory(
                at: vars.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try FileManager.default.createDirectory(
                at: helper.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data(count: 64).write(to: disk)
            try Data(count: 4).write(to: vars)
            let script = """
            #!/bin/sh
            printf '%s\\n' "$@" | "\(try NativeTestPython.executable().path)" -c 'import json,sys; print(json.dumps(sys.stdin.read().splitlines()))' >> "\(log.path)"
            if [ "$1" = size ]; then printf 'disk_bytes 64\\nvars_bytes 4\\n'; elif [ "$1" = create ]; then
                mkdir -p "$4"; printf '{}' > "$4/manifest.json"
                \(afterCreate)
            fi
            """
            try Data(script.utf8).write(to: helper)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o755],
                ofItemAtPath: helper.path
            )
            let config = VMConfig(
                id: id, name: "개발 VM",
                displayName: "개발 VM",
                backendKind: backend,
                bootMode: bootMode,
                bundlePath: bundle.path,
                runnerPath: "",
                launchSpecPath: "",
                handoffPath: "",
                sshKeyPath: "",
                sshUser: "",
                leasesPath: "",
                guestName: "Windows",
                displayWidth: 1280,
                displayHeight: 800,
                installPending: pending,
                memMiB: 6144,
                cpuCount: 4,
                experimental3DAllowed: false
            )
            try JSONEncoder().encode(config).write(to: entry.appendingPathComponent("vm.json"))
        }

        func invocations() throws -> [[String]] {
            try String(contentsOf: log, encoding: .utf8)
                .split(separator: "\n")
                .map { try JSONDecoder().decode([String].self, from: Data($0.utf8)) }
        }

        func remove() {
            try? FileManager.default.removeItem(at: root)
        }
    }
}
