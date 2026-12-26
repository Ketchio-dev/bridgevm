import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfStorageSettingsTests: XCTestCase {
    private func prepareMedia(_ config: HvfEngineConfig, snapshot: URL, root: URL) throws -> URL {
        let helper = root.appendingPathComponent("target/release/examples/snapshot_pair_cli")
        let fm = FileManager.default
        for url in [URL(fileURLWithPath: config.targetDiskPath), URL(fileURLWithPath: config.uefiVarsPath),
                    snapshot.appendingPathComponent("manifest.json"), helper] {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: url)
        }
        try Data("#!/bin/sh\n: > \"$0.ran\"\nexit 1\n".utf8).write(to: helper)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        return helper
    }

    func testRegistrationChangesDuringFinalAdmissionAndLiveSave() async throws {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        let saved = f.config()
        f.save(saved)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let config = session.config, model = session.snapshotModel
        let bundle = try XCTUnwrap(HvfDiskGrow.bundle(config: config))
        let snapshot = HvfWindowsSnapshotStore.directory(bundle: bundle).appendingPathComponent("latest.snapshot")
        let helper = try prepareMedia(config, snapshot: snapshot, root: f.root)
        let marker = helper.path + ".ran"
        let fm = FileManager.default
        var changed = saved
        changed.bundlePath = f.root.appendingPathComponent("replacement").path
        let admission = session.reservedWorkAdmission
        func replaceOnCheck(_ number: Int) {
            var checks = 0
            session.reservedWorkAdmission = { id, report in
                let refusal = admission?(id, report)
                checks += 1
                if checks == number { XCTAssertTrue(VMLibrary.save(changed, rootURL: f.root)) }
                return refusal
            }
        }
        replaceOnCheck(2) // reserve, validate in the scheduled grow task
        let plan = try XCTUnwrap(HvfDiskGrow.plan(config: config, repoRoot: f.root))
        await session.growDisk(plan, from: 2, toGiB: 2)?.value
        XCTAssertFalse(fm.fileExists(atPath: marker))
        XCTAssertTrue(session.diskGrowNotice?.contains("Refresh Library") == true)
        XCTAssertTrue(VMLibrary.save(saved, rootURL: f.root))
        replaceOnCheck(4) // reserve, plan, command entry, last check before snapshot I/O
        await model.create { try await session.runSnapshot($0, configuration: config) }?.value
        XCTAssertFalse(fm.fileExists(atPath: marker))
        XCTAssertTrue(model.status?.contains("Refresh Library") == true, model.status ?? "")
        XCTAssertTrue(VMLibrary.save(saved, rootURL: f.root))
        replaceOnCheck(4)
        let restore = try XCTUnwrap(model.confirmation(for: .restore, snapshotDate: Date()) {
            try await session.runSnapshot($0, configuration: config, target: snapshot)
        })
        await model.confirm(restore)?.value
        XCTAssertFalse(fm.fileExists(atPath: marker))
        XCTAssertTrue(model.status?.contains("Refresh Library") == true, model.status ?? "")
        XCTAssertTrue(VMLibrary.save(saved, rootURL: f.root))
        session.reservedWorkAdmission = admission
        let input = URL(fileURLWithPath: config.evidenceDir).appendingPathComponent("input.ctl")
        try fm.createDirectory(at: input.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: input)
        session.connectionState = .booting
        session.beginOwnedInputBoot()
        let work = model.create { try await session.runSnapshot($0, configuration: config) }
        for _ in 0..<100 where session.liveSaveReply == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(session.liveSaveReply)
        XCTAssertTrue(VMLibrary.save(changed, rootURL: f.root))
        session.liveSaveReported("BVSAVE saved")
        await work?.value
        XCTAssertFalse(fm.fileExists(atPath: marker))
        XCTAssertTrue(model.status?.contains("Refresh Library") == true, model.status ?? "")
        XCTAssertFalse(session.preparingSnapshot)
    }

    func testRetainedControlsAfterRegistrationChanges() async throws {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        let saved = f.config(), other = f.config("other")
        f.save(saved); f.save(other)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        XCTAssertNil(session.saveLibraryPreference("Memory", publish: { VMRegistrationWriter.commit($0, to: $1) }) {
            $0.memMiB = 8192
        })
        let config = session.config, model = session.snapshotModel
        let bundle = try XCTUnwrap(HvfDiskGrow.bundle(config: config))
        let snapshot = HvfWindowsSnapshotStore.directory(bundle: bundle).appendingPathComponent("latest.snapshot")
        let helper = try prepareMedia(config, snapshot: snapshot, root: f.root)
        let fm = FileManager.default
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
        await session.growDisk(plan, from: 2, toGiB: 2)?.value
        XCTAssertFalse(fm.fileExists(atPath: helper.path + ".ran"))
        XCTAssertTrue(session.diskGrowNotice?.contains("Refresh Library") == true)
        library.reload()
        await model.confirm(question)?.value
        XCTAssertTrue(model.failed, model.status ?? "")
        XCTAssertTrue(fm.fileExists(atPath: snapshot.path))
    }
}
