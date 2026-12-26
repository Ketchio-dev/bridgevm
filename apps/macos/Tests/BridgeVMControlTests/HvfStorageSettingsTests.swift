import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfStorageSettingsTests: XCTestCase {
    func testRetainedControlsAfterRegistrationChanges() async throws {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        let saved = f.config(), other = f.config("other")
        f.save(saved); f.save(other)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let config = session.config, model = session.snapshotModel
        let bundle = try XCTUnwrap(HvfDiskGrow.bundle(config: config))
        let snapshot = HvfWindowsSnapshotStore.directory(bundle: bundle).appendingPathComponent("latest.snapshot")
        let helper = f.root.appendingPathComponent("target/release/examples/snapshot_pair_cli")
        let fm = FileManager.default
        for url in [URL(fileURLWithPath: config.targetDiskPath), URL(fileURLWithPath: config.uefiVarsPath),
                    snapshot.appendingPathComponent("manifest.json"), helper] {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: url)
        }
        try Data("#!/bin/sh\n: > \"$0.ran\"\nexit 1\n".utf8).write(to: helper)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        // A temporary disconnect doesn’t require a new session or a different VM selection.
        let offline = f.root.appendingPathComponent("offline")
        try fm.moveItem(at: bundle, to: offline)
        XCTAssertNil(HvfDiskGrow.plan(config: config, repoRoot: f.root))
        XCTAssertTrue(HvfWindowsSnapshotStore.list(bundle: bundle).isEmpty)
        try fm.moveItem(at: offline, to: bundle)
        library.reload()
        XCTAssertTrue(library.hvfRuntimeDetailSession(for: saved) === session)
        let plan = try XCTUnwrap(HvfDiskGrow.plan(config: config, repoRoot: f.root))
        let entry = try XCTUnwrap(HvfWindowsSnapshotStore.list(bundle: bundle).first)
        let question = try XCTUnwrap(model.confirmation(for: .delete, snapshotDate: entry.date) {
            try await session.runSnapshot($0, configuration: config, target: entry.url)
        })
        library.selectedID = other.slug
        session.connectionState = .connected(host: "WIN")
        model.rename(snapshot, to: "First", bundle: bundle, session: session)
        XCTAssertEqual(HvfWindowsSnapshotStore.list(bundle: bundle).first?.name, "First")
        let second = snapshot.deletingLastPathComponent().appendingPathComponent("second.snapshot")
        try fm.copyItem(at: snapshot, to: second)
        try await session.runSnapshot(.delete, configuration: config, target: second)
        XCTAssertFalse(fm.fileExists(atPath: second.path))
        XCTAssertEqual(library.selectedID, other.slug)
        session.connectionState = .stopped

        var replacement = saved
        replacement.bundlePath = other.bundlePath
        XCTAssertTrue(VMLibrary.save(replacement, rootURL: f.root))
        model.rename(snapshot, to: "Wrong VM", bundle: bundle, session: session)
        XCTAssertEqual(HvfWindowsSnapshotStore.list(bundle: bundle).first?.name, "First")
        let restore = try XCTUnwrap(model.confirmation(for: .restore, snapshotDate: entry.date) {
            try await session.runSnapshot($0, configuration: config, target: entry.url)
        })
        await model.confirm(restore)?.value
        XCTAssertTrue(model.status?.contains("Refresh Library") == true, model.status ?? "")
        XCTAssertFalse(fm.fileExists(atPath: helper.path + ".ran"))
        await session.growDisk(plan, toGiB: 2)?.value
        XCTAssertFalse(fm.fileExists(atPath: helper.path + ".ran"))
        XCTAssertTrue(session.diskGrowNotice?.contains("Refresh Library") == true)
        library.reload()
        await model.confirm(question)?.value
        XCTAssertTrue(model.failed, model.status ?? "")
        XCTAssertTrue(fm.fileExists(atPath: snapshot.path))
    }
}
