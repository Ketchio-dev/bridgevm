import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfSavedSnapshotExportTests: XCTestCase {
    func testCurrentBackupExportsTheManagedGenerationWithoutASnapshotAndNeverOverwrites() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture(); defer { fixture.clean() }
        let (library, session, folder) = try prepare(fixture)
        defer { withExtendedLifetime(library) {} }
        let config = session.config, model = session.snapshotModel, files = FileManager.default
        let bundle = try XCTUnwrap(HvfDiskGrow.bundle(config: config))
        let selected = try XCTUnwrap(HvfWindowsSnapshotStore.list(bundle: bundle).first)
        let helper = try HvfWindowsSnapshotCommand.helper(in: session.repoRoot)
        let disk = config.targetDiskPath, vars = config.uefiVarsPath
        try Data([7]).write(to: URL(fileURLWithPath: disk))
        try Data([8]).write(to: URL(fileURLWithPath: vars))
        _ = try HvfWindowsSnapshotCommand.invoke(helper, ["restore", selected.url.path, disk, vars])
        let history = HvfWindowsSnapshotStore.directory(bundle: bundle)
        try files.removeItem(at: history)
        func export() -> Task<Void, Never>? { model.exportCurrent(to: folder, session: session, configuration: config) }
        let job = try XCTUnwrap(export())
        XCTAssertTrue(model.busy && model.exporting && session.preparingSnapshot)
        XCTAssertNil(session.reserveRuntimeMutation(kind: .diskGrow))
        XCTAssertNil(export())
        await job.value
        XCTAssertFalse(model.failed, model.status ?? "")
        XCTAssertFalse(session.preparingSnapshot || model.busy || model.exporting)
        let first = try XCTUnwrap(files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
        XCTAssertTrue(model.status?.contains(first.lastPathComponent) == true)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: first.path).sorted(), ["disk.raw", "manifest.json", "vars.fd"])
        XCTAssertEqual(try Data(contentsOf: first.appendingPathComponent("disk.raw")), Data([1, 2]))
        XCTAssertEqual(try Data(contentsOf: first.appendingPathComponent("vars.fd")), Data([3, 4]))
        _ = try HvfWindowsSnapshotCommand.invoke(helper, ["verify", first.path])
        try Data([9]).write(to: first.appendingPathComponent("disk.raw"))
        await export()?.value
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path).count, 2)
        XCTAssertEqual(try Data(contentsOf: first.appendingPathComponent("disk.raw")), Data([9]))
        XCTAssertFalse(files.fileExists(atPath: history.path))
    }

    func testCurrentBackupRechecksThePickerAndCancelsWithoutPublishing() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture(); defer { fixture.clean() }
        let (library, session, folder) = try prepare(fixture)
        defer { withExtendedLifetime(library) {} }
        let config = session.config, model = session.snapshotModel
        func export() -> Task<Void, Never>? { model.exportCurrent(to: folder, session: session, configuration: config) }
        session.connectionState = .connected(host: "WIN")
        XCTAssertNil(export())
        session.connectionState = .stopped
        let job = try XCTUnwrap(export())
        model.cancelCheck()
        await job.value
        XCTAssertEqual(model.status, "System disk export canceled.")
        XCTAssertFalse(session.preparingSnapshot)
        let bundle = try XCTUnwrap(HvfDiskGrow.bundle(config: config))
        await model.exportCurrent(to: bundle, session: session, configuration: config)?.value
        XCTAssertTrue(model.failed && model.status?.contains("outside") == true)
        try Data([1]).write(to: HvfSuspend.stateURL(bundlePath: bundle.path))
        XCTAssertNil(export())
        XCTAssertEqual(model.status, session.resumeFirstNotice)
        try FileManager.default.removeItem(at: HvfSuspend.stateURL(bundlePath: bundle.path))
        var changed = fixture.config(); changed.name = "Another VM"; fixture.save(changed)
        XCTAssertNil(export())
        XCTAssertEqual(model.status, HvfEngineSession.refreshStorage)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    func testSaveCurrentAndRestoreKeepsThePairThatWasAboutToBeReplaced() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture(); defer { fixture.clean() }
        let (library, session, _) = try prepare(fixture)
        defer { withExtendedLifetime(library) {} }
        let config = session.config, model = session.snapshotModel
        let bundle = try XCTUnwrap(HvfDiskGrow.bundle(config: config))
        let selected = try XCTUnwrap(HvfWindowsSnapshotStore.list(bundle: bundle).first)
        let disk = URL(fileURLWithPath: config.targetDiskPath), vars = URL(fileURLWithPath: config.uefiVarsPath)
        try Data([8, 8]).write(to: disk)
        try Data([9, 9]).write(to: vars)
        let syntheticTPM = HvfLiveSnapshot.savedTPM(bundle: bundle)
        try FileManager.default.createDirectory(at: syntheticTPM.deletingLastPathComponent(), withIntermediateDirectories: true)
        let question = try XCTUnwrap(model.confirmation(for: .restore, snapshotDate: selected.date,
            label: selected.label, live: true, saveFirst: {
                try await session.runSnapshot($0, configuration: config, target: selected.url, savingCurrent: true)
            }) { _ in XCTFail("Never fall back to a plain restore"); return nil })
        XCTAssertTrue(question.message(hasDataDisks: false).contains("Save Current and Restore"))
        XCTAssertEqual(HvfWindowsSnapshotStore.list(bundle: bundle).count, 1)
        session.connectionState = .connected(host: "WIN")
        await model.confirm(question, savingCurrent: true)?.value
        XCTAssertTrue(model.failed)
        XCTAssertEqual(HvfWindowsSnapshotStore.list(bundle: bundle).count, 1)
        session.connectionState = .stopped
        let memory = HvfLiveSnapshot.stateFile(selected.url)
        try Data("BVMSUSP2".utf8).write(to: memory)
        await model.confirm(question, savingCurrent: true)?.value
        XCTAssertTrue(model.failed)
        XCTAssertTrue(model.status?.contains("saved session") == true)
        XCTAssertFalse(model.status?.contains("Check the snapshot list") == true)
        XCTAssertEqual(HvfWindowsSnapshotStore.list(bundle: bundle).count, 1)
        XCTAssertFalse(session.isSuspended)
        try HvfMediaImportTestSupport.legacySession.write(to: memory)
        let restore = try XCTUnwrap(model.confirm(question, savingCurrent: true))
        XCTAssertTrue(model.busy)
        XCTAssertNil(model.confirm(question))
        await restore.value
        XCTAssertFalse(model.failed, model.status ?? "")
        XCTAssertFalse(session.preparingSnapshot)
        let saved = HvfWindowsSnapshotStore.list(bundle: bundle)
        XCTAssertEqual(saved.count, 2)
        let backup = try XCTUnwrap(saved.first { $0.id != selected.id })
        XCTAssertEqual(backup.name, "Before restore")
        XCTAssertTrue(model.status?.contains(backup.id) == true)
        XCTAssertFalse(backup.live)
        XCTAssertEqual(try Data(contentsOf: backup.url.appendingPathComponent("disk.raw")), Data([8, 8]))
        XCTAssertEqual(try Data(contentsOf: backup.url.appendingPathComponent("vars.fd")), Data([9, 9]))
        XCTAssertEqual(try Data(contentsOf: HvfSuspend.stateURL(bundlePath: bundle.path)), HvfMediaImportTestSupport.legacySession)
        XCTAssertEqual(try Data(contentsOf: syntheticTPM), Data([6]))
        let helper = try HvfWindowsSnapshotCommand.helper(in: session.repoRoot)
        let digest = try HvfWindowsSnapshotCommand.invoke(helper, ["digest", disk.path, vars.path])
        XCTAssertEqual(digest, try HvfWindowsSnapshotCommand.invoke(helper, ["digest",
            selected.url.appendingPathComponent("disk.raw").path, selected.url.appendingPathComponent("vars.fd").path]))
    }

    func testSaveFirstWithADamagedRestoreSourceKeepsTheNewSnapshot() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture(); defer { fixture.clean() }
        let (library, session, _) = try prepare(fixture)
        defer { withExtendedLifetime(library) {} }
        let config = session.config, model = session.snapshotModel
        let bundle = try XCTUnwrap(HvfDiskGrow.bundle(config: config))
        let entry = try XCTUnwrap(HvfWindowsSnapshotStore.list(bundle: bundle).first)
        try Data([0, 0]).write(to: entry.url.appendingPathComponent("disk.raw"))
        let question = try XCTUnwrap(model.confirmation(for: .restore, snapshotDate: entry.date, saveFirst: {
            try await session.runSnapshot($0, configuration: config, target: entry.url, savingCurrent: true)
        }) { _ in XCTFail("Never retry"); return nil })
        await model.confirm(question, savingCurrent: true)?.value
        XCTAssertTrue(model.failed)
        XCTAssertTrue(model.status?.contains("Check the snapshot list") == true)
        let saved = HvfWindowsSnapshotStore.list(bundle: bundle)
        XCTAssertEqual(saved.count, 2)
        let backup = try XCTUnwrap(saved.first { $0.id != entry.id })
        XCTAssertEqual(try Data(contentsOf: backup.url.appendingPathComponent("disk.raw")), Data([1, 2]))
        XCTAssertEqual(try Data(contentsOf: backup.url.appendingPathComponent("vars.fd")), Data([3, 4]))
        XCTAssertFalse(session.isSuspended)
        XCTAssertFalse(session.preparingSnapshot)
    }

    func testExportsSelectedPairWhileRunningWithoutReplacingAnEarlierExport() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture(); defer { fixture.clean() }
        let (library, session, folder) = try prepare(fixture)
        defer { withExtendedLifetime(library) {} }
        let config = session.config, model = session.snapshotModel
        let bundle = try XCTUnwrap(HvfDiskGrow.bundle(config: config))
        let disk = URL(fileURLWithPath: config.targetDiskPath), vars = URL(fileURLWithPath: config.uefiVarsPath)
        let selected = try XCTUnwrap(HvfWindowsSnapshotStore.list(bundle: bundle).first)
        XCTAssertTrue(selected.live)
        try Data([8, 8]).write(to: disk)
        try Data([9, 9]).write(to: vars)
        await model.create { try await session.runSnapshot($0, configuration: config) }?.value
        XCTAssertNotEqual(HvfWindowsSnapshotStore.list(bundle: bundle).first?.id, selected.id)
        session.connectionState = .connected(host: "WIN")
        defer { session.connectionState = .stopped }
        let task = try XCTUnwrap(model.export(selected, to: folder, session: session, configuration: config))
        XCTAssertTrue(model.exporting && model.busy && session.preparingSnapshot)
        XCTAssertNil(model.verify(selected, session: session, configuration: config))
        await task.value
        XCTAssertFalse(model.failed, model.status ?? "")
        XCTAssertFalse(session.preparingSnapshot)
        let files = FileManager.default
        let first = try XCTUnwrap(files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
        XCTAssertTrue(model.status?.contains(first.lastPathComponent) == true)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: first.path).sorted(), ["disk.raw", "manifest.json", "vars.fd"])
        XCTAssertEqual(try Data(contentsOf: first.appendingPathComponent("disk.raw")), Data([1, 2]))
        XCTAssertEqual(try Data(contentsOf: first.appendingPathComponent("vars.fd")), Data([3, 4]))
        let manifest = try Data(contentsOf: first.appendingPathComponent("manifest.json"))
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: manifest) as? [String: Any])
        XCTAssertEqual(fields["vm_id"] as? String, fixture.config().slug)
        let previous = first.appendingPathComponent("vars.fd")
        try Data([0, 0]).write(to: previous)
        await model.export(selected, to: folder, session: session, configuration: config)?.value
        XCTAssertFalse(model.failed, model.status ?? "")
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path).count, 2)
        XCTAssertEqual(try Data(contentsOf: previous), Data([0, 0]))
        XCTAssertEqual(try Data(contentsOf: disk), Data([8, 8]))
        XCTAssertEqual(try Data(contentsOf: vars), Data([9, 9]))

        // The selected row disappeared while the picker was open. Never switch to the newest one.
        try files.removeItem(at: selected.url)
        await model.export(selected, to: folder, session: session, configuration: config)?.value
        XCTAssertTrue(model.failed)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path).count, 2)
    }

    func testCanceledOrDamagedSnapshotLeavesNoOutputEvenWithoutACurrentPair() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture(); defer { fixture.clean() }
        let (library, session, folder) = try prepare(fixture)
        defer { withExtendedLifetime(library) {} }
        let config = session.config, model = session.snapshotModel
        let bundle = try XCTUnwrap(HvfDiskGrow.bundle(config: config))
        let selected = try XCTUnwrap(HvfWindowsSnapshotStore.list(bundle: bundle).first)
        let task = try XCTUnwrap(model.export(selected, to: folder, session: session, configuration: config))
        model.cancelCheck()
        await task.value
        XCTAssertEqual(model.status, "Snapshot export canceled.")
        XCTAssertFalse(session.preparingSnapshot || model.busy || model.exporting)
        XCTAssertNil(model.checkHandle)
        let files = FileManager.default
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path), [])
        try files.removeItem(atPath: config.targetDiskPath)
        try files.removeItem(atPath: config.uefiVarsPath)
        await model.export(selected, to: folder, session: session, configuration: config)?.value
        XCTAssertFalse(model.failed, model.status ?? "")
        let saved = try files.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(saved.count, 1)
        try Data([0, 0]).write(to: selected.url.appendingPathComponent("disk.raw"))
        await model.export(selected, to: folder, session: session, configuration: config)?.value
        XCTAssertTrue(model.failed)
        XCTAssertTrue(model.status?.contains("failed verification") == true, model.status ?? "")
        XCTAssertFalse(session.preparingSnapshot || model.busy)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path), saved)
    }

    func testPickerCannotExportIntoAliasedSourceMissingFolderOrAfterReRegistration() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture(); defer { fixture.clean() }
        let (library, session, folder) = try prepare(fixture)
        defer { withExtendedLifetime(library) {} }
        let config = session.config, model = session.snapshotModel
        let bundle = try XCTUnwrap(HvfDiskGrow.bundle(config: config))
        let selected = try XCTUnwrap(HvfWindowsSnapshotStore.list(bundle: bundle).first)
        let files = FileManager.default
        let alias = fixture.root.appendingPathComponent("alias")
        try files.createSymbolicLink(at: alias, withDestinationURL: selected.url)
        let original = try files.contentsOfDirectory(atPath: selected.url.path).sorted()
        await model.export(selected, to: alias, session: session, configuration: config)?.value
        XCTAssertTrue(model.failed && model.status?.contains("outside") == true, model.status ?? "")
        XCTAssertEqual(try files.contentsOfDirectory(atPath: selected.url.path).sorted(), original)
        let other = fixture.config("other")
        fixture.save(other)
        let entry = fixture.root.appendingPathComponent(other.slug)
        let before = try files.contentsOfDirectory(atPath: entry.path).sorted()
        await model.export(selected, to: entry, session: session, configuration: config)?.value
        XCTAssertTrue(model.failed, "Deleting the other VM would delete this backup too")
        XCTAssertEqual(try files.contentsOfDirectory(atPath: entry.path).sorted(), before)
        let missing = folder.appendingPathComponent("gone")
        await model.export(selected, to: missing, session: session, configuration: config)?.value
        XCTAssertTrue(model.failed)
        XCTAssertFalse(files.fileExists(atPath: missing.path))
        var replacement = fixture.config()
        replacement.bundlePath = fixture.root.appendingPathComponent("replacement").path
        fixture.save(replacement)
        await model.export(selected, to: folder, session: session, configuration: config)?.value
        XCTAssertEqual(model.status, HvfEngineSession.refreshStorage)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path), [])
    }

    /// A crash mid-export left a hidden copy on the backup drive, and the next export asked for more space.
    func testAnExportRemovesAbandonedWorkButKeepsLockedWorkAndAnOrphanedHelpers() throws {
        let f = try HvfRuntimeSessionStoreFixture(); defer { f.clean() }
        let (folder, export) = try prepareDataDisk(f)
        let files = FileManager.default
        func work() throws -> URL {
            let url = folder.appendingPathComponent(".bridgevm-export-" + UUID().uuidString)
            try files.createDirectory(at: url, withIntermediateDirectories: true)
            try Data([1]).write(to: url.appendingPathComponent("copy"))
            return url
        }
        let locked = try work(), orphaned = try work()
        _ = try work()
        let holder = try WorkFolderLockProbe(locked); defer { holder.stop() }
        XCTAssertTrue(holder.locked)
        // The app died, so nothing holds the lock, but its helper still names the folder on its command line.
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/usr/bin/tail")
        helper.arguments = ["-f", orphaned.appendingPathComponent("copy").path]
        helper.standardOutput = FileHandle.nullDevice
        try helper.run()
        defer { if helper.isRunning { helper.terminate() } }

        let first = try export {}
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path).sorted(),
                       [locked.lastPathComponent, orphaned.lastPathComponent, first.lastPathComponent].sorted())
        holder.stop()
        helper.terminate(); helper.waitUntilExit()
        let second = try export {}
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path).sorted(),
                       [first.lastPathComponent, second.lastPathComponent].sorted())
    }

    func testARunningExportHoldsItsLockAndSurvivesAnotherExportToTheSameFolder() throws {
        let f = try HvfRuntimeSessionStoreFixture(); defer { f.clean() }
        let (folder, export) = try prepareDataDisk(f)
        let files = FileManager.default
        var other: URL?
        let output = try export {
            let name = try XCTUnwrap(files.contentsOfDirectory(atPath: folder.path).first { $0.hasPrefix(".bridgevm-export-") })
            let probe = try WorkFolderLockProbe(folder.appendingPathComponent(name))
            XCTAssertFalse(probe.locked, "Another process must not get a running export's lock")
            probe.stop()
            other = try export {}
        }
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path).sorted(),
                       [output.lastPathComponent, try XCTUnwrap(other).lastPathComponent].sorted())
        for url in [output, try XCTUnwrap(other)] {
            XCTAssertEqual(try Data(contentsOf: url), Data(repeating: 127, count: 1024))
        }
    }

    /// Renaming the chosen folder in Finder during a long export left the hidden copy in the renamed folder.
    func testRenamingTheDestinationDuringAnExportLeavesNoHiddenCopyAndKeepsOtherFiles() throws {
        let f = try HvfRuntimeSessionStoreFixture(); defer { f.clean() }
        let (folder, export) = try prepareDataDisk(f)
        let files = FileManager.default, renamed = f.root.appendingPathComponent("Renamed")
        try Data([1]).write(to: folder.appendingPathComponent("notes.txt"))
        XCTAssertThrowsError(try export {
            try files.moveItem(at: folder, to: renamed)
            // Another folder now has the chosen name.
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data([2]).write(to: folder.appendingPathComponent("other.txt"))
        })
        XCTAssertEqual(try files.contentsOfDirectory(atPath: renamed.path), ["notes.txt"])
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path), ["other.txt"])
        let retried = try export {}
        XCTAssertEqual(try Data(contentsOf: retried), Data(repeating: 127, count: 1024))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path).sorted(),
                       ["other.txt", retried.lastPathComponent].sorted())
    }

    /// Between creating a folder and locking it, another process's cleanup can take it for an abandoned one.
    func testNewWorkFoldersSurviveACleanupRunningAtTheSameTime() throws {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("work-race-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // Locks what it finds and removes it a moment later, as a cleanup does after checking for a helper.
        let stop = HvfHelperProcess.CancelHandle(), group = DispatchGroup()
        for _ in 0..<4 {
            DispatchQueue.global().async(group: group) {
                while !stop.isCancelled {
                    for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
                        let url = folder.appendingPathComponent(name), fd = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
                        guard fd >= 0 else { continue }
                        if flock(fd, LOCK_EX | LOCK_NB) == 0 { usleep(500); try? FileManager.default.removeItem(at: url) }
                        close(fd)
                    }
                }
            }
        }
        defer { stop.cancel(); group.wait() }
        for _ in 0..<100 {
            let work = try HvfCopyWorkFolder(.export, in: folder)
            withExtendedLifetime(work) {
                usleep(2000) // a cleanup that locked it first has removed it by now
                XCTAssertTrue(work.owned)
            }
        }
    }

    /// Exports one data disk; the closure runs when the copy is complete but not yet published.
    private func prepareDataDisk(_ f: HvfRuntimeSessionStoreFixture) throws -> (URL, (() throws -> Void) throws -> URL) {
        let vm = f.config(); f.save(vm)
        let folder = f.root.appendingPathComponent("Export here"), source = HvfDataDisks.url("data-1.raw", bundlePath: vm.bundlePath)
        for url in [folder, source.deletingLastPathComponent()] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        try Data(repeating: 127, count: 1024).write(to: source)
        let identity = try XCTUnwrap(HvfDataDisks.removal(at: source))
        let context = HvfLibraryLaunchContext(config: vm, rootURL: f.root)
        return (folder, { try HvfSavedSnapshotExport.copyDataDisk(source, identity: identity, to: folder, context: context,
            helper: HvfMediaImportTestSupport.helper, beforePublish: $0) })
    }

    private func prepare(_ fixture: HvfRuntimeSessionStoreFixture) throws -> (LibraryModel, HvfEngineSession, URL) {
        let saved = fixture.config()
        fixture.save(saved)
        let library = fixture.library()
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let bundle = try XCTUnwrap(HvfDiskGrow.bundle(config: session.config))
        let folder = fixture.root.appendingPathComponent("Export here", isDirectory: true)
        let disk = URL(fileURLWithPath: session.config.targetDiskPath), vars = URL(fileURLWithPath: session.config.uefiVarsPath)
        let helper = session.repoRoot.appendingPathComponent("target/release/examples/snapshot_pair_cli")
        let files = FileManager.default
        for directory in [folder, disk.deletingLastPathComponent(), vars.deletingLastPathComponent(), helper.deletingLastPathComponent()] {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try files.copyItem(at: HvfMediaImportTestSupport.helper, to: helper)
        try Data([1, 2]).write(to: disk)
        try Data([3, 4]).write(to: vars)
        let savedPair = HvfWindowsSnapshotStore.directory(bundle: bundle).appendingPathComponent("20240101-010203.snapshot")
        _ = try HvfWindowsSnapshotCommand.invoke(helper, ["create", disk.path, vars.path, savedPair.path, "original-vm"])
        try HvfMediaImportTestSupport.legacySession.write(to: HvfLiveSnapshot.stateFile(savedPair))
        try Data([6]).write(to: HvfLiveSnapshot.tpmFile(savedPair))
        try HvfWindowsSnapshotStore.rename(savedPair, to: "Before / update", bundle: bundle)
        return (library, session, folder)
    }
}

/// A separate process that tries to lock a folder and keeps the lock until stopped. The folder is its
/// working directory, not an argument, so only the lock can tell that the folder is in use.
final class WorkFolderLockProbe {
    let locked: Bool
    private let process = Process(), input = Pipe()

    init(_ folder: URL) throws {
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = ["-MFcntl=:DEFAULT,:flock", "-e", """
            $| = 1; sysopen(my $d, ".", O_RDONLY) or die $!;
            print flock($d, LOCK_EX | LOCK_NB) ? "locked" : "busy"; <STDIN>;
            """]
        process.currentDirectoryURL = folder
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        locked = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self) == "locked"
    }

    func stop() {
        try? input.fileHandleForWriting.close()
        process.waitUntilExit()
    }
}
