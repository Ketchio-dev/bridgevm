import Darwin
import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfWindowsInstallFinalizationTests: XCTestCase {
    typealias Fixture = HvfWindowsInstallStagingFixture

    private func installed(_ log: String = "BVINSTALL ok\n") throws -> Fixture {
        let f = try Fixture()
        addTeardownBlock { f.remove() }
        try f.register()
        _ = try f.writeInstallerOutputs(log: Data(log.utf8))
        try FileManager.default.createDirectory(at: f.plan.files.iso.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("iso".utf8).write(to: f.plan.files.iso)
        return f
    }

    private func pending(_ f: Fixture) throws -> Bool? {
        try JSONDecoder().decode(VMConfig.self, from: Data(contentsOf: f.configURL)).installPending
    }

    private func assertSaved(_ f: Fixture, _ label: String = "") throws {
        let files = f.plan.files
        XCTAssertEqual(try Data(contentsOf: files.disk), Data(count: 4096), label)
        XCTAssertEqual(try Data(contentsOf: files.vars), Data(repeating: 0x31, count: 8192), label)
        XCTAssertEqual(try String(contentsOf: files.log, encoding: .utf8), "BVINSTALL ok\n", label)
        for url in [files.receipt, files.doneRequest, files.control] {
            XCTAssertNotNil(Fixture.status(url), "\(label) \(url.lastPathComponent)")
        }
        for url in [files.staging, files.pendingRequest, files.iso] {
            XCTAssertNil(Fixture.status(url), "\(label) \(url.lastPathComponent)")
        }
    }

    /// A crash between any two steps leaves the VM pending or complete, and the next scan completes it.
    func testACrashAtAnyStepIsFinishedByTheNextScan() throws {
        for crash in 0...3 {
            let f = try installed()
            XCTAssertThrowsError(try f.finalize(crashingAt: crash))
            XCTAssertEqual(try pending(f), crash < 3, "vm.json is published last (crash \(crash))")
            XCTAssertNil(try f.reconcile().issue)
            XCTAssertEqual(try pending(f), false)
            try assertSaved(f, "crash \(crash)")
            XCTAssertEqual(try f.reconcile().config.installPending, false)
        }
        let f = try installed()
        try f.finalize()
        try assertSaved(f, "no crash")
    }

    func testReusedSlugCannotPublishAnInstallForAnotherBundle() throws {
        let a = try installed(), b = try installed()
        let original = try Data(contentsOf: a.configURL)
        let stale = try JSONDecoder().decode(VMConfig.self, from: original)
        var replacement = try JSONDecoder().decode(VMConfig.self, from: Data(contentsOf: b.configURL))
        replacement.id = a.plan.slug
        let pendingB = try JSONEncoder().encode(replacement)
        let filesB = b.plan.files
        let requestB = try Data(contentsOf: filesB.pendingRequest)

        // Replace the registration after A's disk is in place but before vm.json is published.
        var replaced = false
        XCTAssertThrowsError(try HvfWindowsInstallFinalization.finalize(plan: a.plan, secureBootSeeder: Fixture.seeder) {
            if !replaced, Fixture.status(a.finalDisk) != nil {
                try pendingB.write(to: a.configURL, options: .atomic)
                replaced = true
            }
        })
        XCTAssertTrue(replaced)
        XCTAssertEqual(try Data(contentsOf: a.configURL), pendingB)
        XCTAssertTrue(a.plan.files.isInterrupted)
        let retry = HvfWindowsInstallFinalization.reconcile(config: stale, libraryRoot: a.library,
                                                            secureBootSeeder: Fixture.seeder)
        XCTAssertNotNil(retry.issue)
        XCTAssertEqual(try a.reconcile().config.installPending, true)
        XCTAssertEqual(try Data(contentsOf: a.configURL), pendingB)
        XCTAssertEqual(try Data(contentsOf: filesB.pendingRequest), requestB)
        XCTAssertEqual(try Data(contentsOf: filesB.iso), Data("iso".utf8))
        XCTAssertNotNil(Fixture.status(filesB.stagedDisk))
        XCTAssertNil(Fixture.status(filesB.disk))

        try original.write(to: a.configURL, options: .atomic)
        let recovered = try a.reconcile()
        XCTAssertNil(recovered.issue)
        XCTAssertEqual(recovered.config.installPending, false)
        try assertSaved(a)
    }

    func testInFlightSettingsAndEquivalentBundleSpellingSurviveTheSave() throws {
        let f = try installed()
        let alias = f.root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: f.root)
        var updated = try JSONDecoder().decode(VMConfig.self, from: Data(contentsOf: f.configURL))
        updated.bundlePath = alias.path + "/./" + f.bundle.lastPathComponent + "/"
        updated.displayName = "Updated during setup"
        try HvfWindowsInstallFinalization.finalize(plan: f.plan, secureBootSeeder: { vars, disk in
            try JSONEncoder().encode(updated).write(to: f.configURL, options: .atomic)
            return try Fixture.seeder(vars, disk)
        })
        updated.installPending = false
        XCTAssertEqual(try f.reconcile().config, updated)
        try assertSaved(f)
    }

    func testASeedingFailureKeepsTheInstallationForTheNextScan() throws {
        let f = try installed()
        XCTAssertThrowsError(try HvfWindowsInstallFinalization.finalize(plan: f.plan, secureBootSeeder: { vars, _ in
            try Data("partial".utf8).write(to: URL(fileURLWithPath: vars))
            throw Fixture.InjectedCrash()
        }))
        XCTAssertNil(try f.reconcile().issue)
        try assertSaved(f)
    }

    func testAnUnrecoverableInstallationStaysPendingAndSaysWhy() throws {
        let f = try installed()
        XCTAssertThrowsError(try f.finalize(crashingAt: 0))
        try FileManager.default.removeItem(at: f.plan.files.stagedDisk)
        let result = try f.reconcile()
        XCTAssertEqual(result.config.installPending, true)
        XCTAssertTrue(result.issue?.hasPrefix("Windows can’t start until setup recovers") == true)
    }

    func testAScanLeavesAnInstallThatIsStillRunningOrSavingAlone() throws {
        let f = try installed()
        XCTAssertEqual(try f.reconcile().config.installPending, true, "Windows Setup has not finished")
        XCTAssertThrowsError(try f.finalize(crashingAt: 0))
        let descriptor = open(f.plan.files.staging.path, O_RDONLY)
        defer { close(descriptor) }
        XCTAssertEqual(flock(descriptor, LOCK_EX), 0)
        let result = try f.reconcile()
        XCTAssertEqual(result.config.installPending, true)
        XCTAssertNil(result.issue)
        XCTAssertNil(Fixture.status(f.finalDisk))
    }

    func testSettingsOfANewerBuildSurviveTheSave() throws {
        let f = try installed()
        let text = try String(contentsOf: f.configURL, encoding: .utf8)
        try text.replacingOccurrences(of: "{\n", with: "{\n  \"aNewerBuildsSetting\" : true,\n")
            .write(to: f.configURL, atomically: true, encoding: .utf8)
        try f.finalize()
        XCTAssertTrue(try String(contentsOf: f.configURL, encoding: .utf8).contains("\"aNewerBuildsSetting\" : true"))
    }

    func testAnEarlierBuildsLeftoversNeverBlockAVM() throws {
        let f = try installed()
        let old = f.plan.files.earlierTransaction
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        XCTAssertEqual(try f.reconcile().config.installPending, true, "Try Again installs afresh")
        try HvfWindowsInstallStaging.prepare(f.plan)
        XCTAssertNil(Fixture.status(old))
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try f.finalize()
        XCTAssertNil(Fixture.status(old), "a finished VM drops the copies")
    }

    func testQueuedSetupDoesNotPrepareOrRecoverAReplacementBundle() async throws {
        for recovering in [false, true] {
            let f = try installed(), queue = HvfWindowsInstallPipelineQueue()
            if recovering { XCTAssertThrowsError(try f.finalize(crashingAt: 0)) }
            let process = HvfWindowsInstallCancellationProcess(gate: .init(), heldRequest: 0)
            let session = HvfWindowsInstallSession(plan: f.plan, validate: { _ in nil }, schedule: queue.enqueue,
                execution: .init(process: process, prepareMedia: { _ in XCTFail("Replaced setup files") },
                                 finalize: { _ in XCTFail("Adopted a different installation") }))
            await session.start()?.value
            let original = f.root.appendingPathComponent("original")
            try FileManager.default.moveItem(at: f.bundle, to: original)
            try FileManager.default.copyItem(at: original, to: f.bundle)
            await queue.runNext()
            XCTAssertEqual(process.requests, 0)
            guard case .failed = session.stage else { return XCTFail("Expected a folder change notice") }
            XCTAssertFalse(session.isRunning)
            XCTAssertEqual(f.plan.files.isInterrupted, recovering)
        }
    }

    func testSuccessfulInstallerCannotPublishIntoAReplacementBundle() async throws {
        let f = try installed(), queue = HvfWindowsInstallPipelineQueue()
        let gate = HvfWindowsInstallCancellationGate()
        let process = HvfWindowsInstallCancellationProcess(gate: gate, heldRequest: 2)
        let session = HvfWindowsInstallSession(plan: f.plan, validate: { _ in nil }, schedule: queue.enqueue,
            execution: .init(process: process, prepareMedia: { _ in }, finalize: { _ in try f.finalize() }))
        await session.start()?.value
        let work = Task { await queue.runNext() }
        let entered = await gate.waitForEntry()
        defer { gate.release() }
        XCTAssertTrue(entered)
        let original = f.root.appendingPathComponent("original")
        let fm = FileManager.default
        try fm.moveItem(at: f.bundle, to: original)
        try fm.copyItem(at: original, to: f.bundle)
        let files = f.plan.files
        try Data("other installation".utf8).write(to: files.stagedDisk)
        gate.release()
        await work.value
        XCTAssertEqual(try pending(f), true)
        XCTAssertNil(Fixture.status(files.disk))
        XCTAssertEqual(try Data(contentsOf: files.stagedDisk), Data("other installation".utf8))
        XCTAssertFalse(files.isInterrupted)
        guard case .failed(let message) = session.stage else { return XCTFail("Unexpected result: \(session.stage)") }
        XCTAssertTrue(message.contains("original VM"), message)
    }

    func testUnconfirmedRegistrationKeepsRecoveryFilesUntilTheLibraryIsAvailable() throws {
        let f = try installed()
        XCTAssertThrowsError(try f.finalize(crashingAt: 3))
        let saved = try JSONDecoder().decode(VMConfig.self, from: Data(contentsOf: f.configURL))
        let offline = f.root.appendingPathComponent("offline")
        try FileManager.default.moveItem(at: f.library, to: offline)
        let result = HvfWindowsInstallFinalization.reconcile(config: saved, libraryRoot: f.library)
        XCTAssertNotNil(result.issue)
        XCTAssertTrue(f.plan.files.isInterrupted)
        XCTAssertNotNil(Fixture.status(f.plan.files.pendingRequest))
        XCTAssertNotNil(Fixture.status(f.plan.files.iso))
        try FileManager.default.moveItem(at: offline, to: f.library)
        XCTAssertNil(try f.reconcile().issue)
        try assertSaved(f)
    }

    func testLateSaveFailureKeepsThePublishedVMAndDoesNotOfferAnotherInstall() async throws {
        let f = try installed(), queue = HvfWindowsInstallPipelineQueue()
        let process = HvfWindowsInstallCancellationProcess(gate: .init(), heldRequest: 0)
        let library = LibraryModel(rootURL: f.library, migrateLegacy: false, installSessionFactory: { plan in
            HvfWindowsInstallSession(plan: plan, validate: { _ in nil }, schedule: queue.enqueue,
                execution: .init(process: process, prepareMedia: { _ in }, finalize: { _ in try f.finalize(crashingAt: 3) }))
        }, installRepoRoot: f.root, startsModelsAutomatically: false)
        let session = library.windowsInstallSession(for: try XCTUnwrap(library.vms.first))
        await session.start()?.value
        await queue.runNext()
        XCTAssertEqual(try pending(f), false)
        XCTAssertEqual(library.vms.first?.installPending, false)
        XCTAssertFalse(library.operationError?.isEmpty ?? true)
        let status = try XCTUnwrap(library.requestOwnedInstall(vmID: f.plan.slug, .installStatus).observation)
        XCTAssertEqual(status.operationID, session.id.uuidString)
        XCTAssertEqual(status.phase, .failed)
        XCTAssertEqual(status.failure, library.operationError)
        XCTAssertFalse(try XCTUnwrap(status.failure).contains("Try Again"))
        XCTAssertTrue(status.cliNextAction(target: f.plan.slug).contains("readiness"))
        XCTAssertThrowsError(try library.requestOwnedInstall(vmID: f.plan.slug, .install)) {
            XCTAssertEqual($0 as? NativeInstallRefusal, .unsupportedTarget)
        }
        XCTAssertEqual(process.requests, 2)
        try assertSaved(f)
    }

    /// Try Again after a failed save must save the finished Windows, not spend half an hour installing again.
    func testTryAgainSavesTheInstalledWindowsWithoutInstallingAgain() async throws {
        let f = try installed()
        let queue = HvfWindowsInstallPipelineQueue()
        let process = HvfWindowsInstallCancellationProcess(gate: .init(), heldRequest: 0)
        var saves = 0, prepares = 0
        let session = HvfWindowsInstallSession(plan: f.plan, validate: { _ in nil }, schedule: queue.enqueue,
            execution: .init(process: process, prepareMedia: { _ in prepares += 1 },
                             finalize: { _ in saves += 1; try f.finalize(crashingAt: saves == 1 ? 1 : nil) }))
        await session.start()?.value
        await queue.runNext()
        XCTAssertEqual(session.stage, .failed(WindowsFileFailureFeedback.finalization))
        await session.start()?.value
        XCTAssertEqual(session.stage, .recovering)
        await queue.runNext()
        XCTAssertEqual(session.stage, .done)
        XCTAssertEqual([process.requests, prepares, saves], [2, 1, 2])
        try assertSaved(f)
    }
}
