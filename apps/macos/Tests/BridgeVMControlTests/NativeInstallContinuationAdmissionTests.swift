import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class NativeInstallContinuationAdmissionTests: XCTestCase {
    private final class ProcessRecorder: HvfWindowsInstallProcessRunning {
        var launches = 0
        func reset() {}
        func cancel() {}
        func run(plan: HvfWindowsInstallPlan, arguments: [String], environment: [String: String],
                 progressLog: URL?, output: @escaping (String) -> Void) async -> Bool {
            if arguments.contains("scripts/build-hvf-windows-scripted-source.sh") { return true }
            launches += 1
            XCTAssertTrue(arguments.contains("scripts/run-hvf-windows-scripted-install.sh"))
            return false // Record launch only; no real process or publication.
        }
    }

    func testRetryDoesNotAdoptAnInstallForAReplacedBundle() async throws {
        let fixture = HvfWindowsInstallStoreFixture(), config = fixture.config()
        defer { fixture.clean() }
        try fixture.save(config)
        let library = fixture.library(), root = fixture.root, id = config.slug
        let owner = try NativeRuntimeControlTestSupport.owner(library)
        defer { owner.close() }
        func request(_ operation: NativeRuntimeCall.Install) async -> NativeCLIInstallResult {
            await Task.detached { NativeCLIInstall.run(rootURL: root, id: id, operation: operation) }.value
        }
        let session = library.windowsInstallSession(for: config)
        let start = try XCTUnwrap(session.start())
        await start.value
        let bundle = URL(fileURLWithPath: config.bundlePath)
        try FileManager.default.moveItem(at: bundle, to: root.appendingPathComponent("previous"))
        try fixture.save(config) // Same registration, same request, different directory.
        let retry = await request(.install)
        XCTAssertFalse(retry.complete, retry.text)
        XCTAssertEqual(retry.disposition, .refused)
        XCTAssertEqual(retry.unavailableReason, "busy")
        XCTAssertEqual(fixture.jobs.count, 1)
        let status = await request(.installStatus)
        XCTAssertEqual(status.observation?.operationID, session.id.uuidString)
        let cancel = await request(.installCancel)
        XCTAssertTrue(cancel.complete, cancel.text)
        await fixture.finishCancelled(session)
    }

    private func run(_ conflict: String) async throws {
        let f = HvfWindowsInstallStoreFixture()
        defer { f.clean() }
        let saved = f.config()
        try f.save(saved)
        let queue = HvfWindowsInstallPipelineQueue()
        defer { queue.discard() }
        let process = ProcessRecorder()
        let gate = HvfWindowsInstallCancellationGate()
        defer { gate.release() }
        var prepared = 0
        var session: HvfWindowsInstallSession?
        var library: LibraryModel!
        library = LibraryModel(rootURL: f.root, migrateLegacy: false, installSessionFactory: { plan in
            let value = HvfWindowsInstallSession(plan: plan, validate: { _ in nil }, schedule: queue.enqueue,
                execution: .init(process: process, prepareMedia: { _ in
                    prepared += 1
                    XCTAssertEqual(library.vms.first { $0.slug == saved.slug }, saved,
                                   "media preparation must not mutate the admitted registration")
                    if conflict == "view" || conflict == "view-config" { await gate.hold() }
                    if conflict == "config" {
                        var changed = saved; changed.memMiB = 8192
                        try f.save(changed); library.reload()
                    }
                }))
            session = value
            return value
        })
        XCTAssertEqual(try library.requestOwnedInstall(vmID: saved.slug, .install).disposition, .accepted)
        for _ in 0..<500 where queue.jobs.isEmpty { try await Task.sleep(nanoseconds: 1_000_000) }
        let active = try XCTUnwrap(session)
        XCTAssertTrue(active.isRunning)
        XCTAssertEqual(queue.jobs.count, 1)
        let pipeline = Task { await queue.runNext() }
        if conflict == "view" || conflict == "view-config" {
            let entered = await gate.waitForEntry()
            XCTAssertTrue(entered)
            XCTAssertTrue(library.windowsInstallSession(for: saved) === active, "the detail view shows the running session")
            if conflict == "view-config" {
                var changed = saved; changed.memMiB = 8192
                try f.save(changed); library.reload()
                XCTAssertThrowsError(try library.requestOwnedInstall(vmID: saved.slug, .install)) {
                    XCTAssertEqual($0 as? NativeInstallRefusal, .busy)
                }
            }
            gate.release()
        }
        await pipeline.value
        XCTAssertEqual(prepared, 1)
        if conflict.isEmpty || conflict == "view" {
            XCTAssertEqual(process.launches, 1, "owning CLI operation must reach installer launch after preparation; stage=\(active.stage)")
        } else {
            XCTAssertEqual(process.launches, 0, "foreign work or changed registration must stay refused")
            guard case .failed = active.stage else { return XCTFail("expected admission refusal, got \(active.stage)") }
        }
    }

    func testOwnedInstallContinuationExcludesItsOwnSessionAndOperation() async throws { try await run("") }
    func testDetailViewAdoptionDuringOwnedPreparationPreservesInstallerLaunch() async throws { try await run("view") }
    func testDetailViewAdoptionStillRejectsChangedRegistration() async throws { try await run("view-config") }
    func testOwnedInstallContinuationRejectsChangedRegistration() async throws { try await run("config") }
}
