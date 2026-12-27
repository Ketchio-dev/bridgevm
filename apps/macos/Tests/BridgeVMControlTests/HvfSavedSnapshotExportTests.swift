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
        XCTAssertEqual(try Data(contentsOf: HvfSuspend.stateURL(bundlePath: bundle.path)), Data([5]))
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
        try Data([5]).write(to: HvfLiveSnapshot.stateFile(savedPair))
        try Data([6]).write(to: HvfLiveSnapshot.tpmFile(savedPair))
        try HvfWindowsSnapshotStore.rename(savedPair, to: "Before / update", bundle: bundle)
        return (library, session, folder)
    }
}
