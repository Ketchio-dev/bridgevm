import Combine
import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class NativeInstallHistoryLifecycleTests: XCTestCase {
    func testObservedGUIRetryCompletionSurvivesRestoringPendingBundle() async throws {
        let fixture = HvfWindowsInstallStoreFixture()
        let config = fixture.config()
        defer { fixture.clean() }
        try fixture.save(config)
        let queue = HvfWindowsInstallPipelineQueue()
        defer { queue.discard() }
        let validator = HvfWindowsInstallValidationProbe(error: "Synthetic first-attempt failure")
        let process = HvfWindowsInstallCancellationProcess(gate: .init(), holdProcess: false)
        let library = LibraryModel(rootURL: fixture.root, migrateLegacy: false, installSessionFactory: { plan in
            HvfWindowsInstallSession(plan: plan, validate: { validator.validate($0) }, schedule: queue.enqueue,
                execution: HvfWindowsInstallExecution(process: process, verifySource: { _ in true },
                    prepareMedia: { plan in
                        try FileManager.default.createDirectory(atPath: plan.stagingDirectory,
                            withIntermediateDirectories: true)
                        try Data(repeating: 0x41, count: 4096).write(to: URL(fileURLWithPath: plan.stagingTargetPath))
                        try Data(repeating: 0x31, count: 8192).write(to: URL(fileURLWithPath: plan.stagingVarsPath))
                    }, finalize: { plan in
                        try HvfWindowsInstallFinalization.finalize(plan: plan,
                            secureBootSeeder: HvfWindowsInstallStagingFixture.seeder)
                    }))
        }, installRepoRoot: fixture.root, startsModelsAutomatically: false)
        let handle = try NativeRuntimeLibraryHandle.open(rootURL: fixture.root, create: false)
        func ask(_ operation: NativeRuntimeCall.Install = .installStatus) throws -> NativeInstallResponse {
            do { return try library.requestOwnedInstall(vmID: config.slug, operation) }
            catch let refusal as NativeInstallRefusal { return .init(disposition: .refused, refusal: refusal) }
        }

        let session = library.windowsInstallSession(for: config)
        let originalIdentity = try XCTUnwrap(NativeRuntimeFileIdentity(directoryAt: config.bundlePath))
        let first = try XCTUnwrap(session.start())
        await first.value
        let failed = try XCTUnwrap(ask().observation)
        XCTAssertEqual(failed.phase, .failed)
        XCTAssertEqual(process.requests, 0)

        // Restore the pending VM from a backup at the same path, with unchanged registration and request.
        let fm = FileManager.default
        let bundle = URL(fileURLWithPath: config.bundlePath)
        let original = fixture.root.appendingPathComponent("old-bundle")
        try fm.moveItem(at: bundle, to: original)
        try fm.copyItem(at: original, to: bundle)
        XCTAssertEqual(try NativeCLIStatusConfigReader.read(library: handle, id: config.slug), config)
        let retryIdentity = try XCTUnwrap(NativeRuntimeFileIdentity(directoryAt: config.bundlePath))
        XCTAssertNotEqual(originalIdentity, retryIdentity)
        XCTAssertTrue(library.windowsInstallSession(for: config) === session)
        validator.setError(nil)

        var publishedStages: [HvfWindowsInstallStage] = []
        let subscription = session.$stage.sink { publishedStages.append($0) }
        defer { subscription.cancel() }
        // This is the same Try Again action used by the install view.
        let retry = try XCTUnwrap(session.start())
        await retry.value
        let running = try XCTUnwrap(ask().observation)
        XCTAssertEqual(running.phase, .preparingSource)
        XCTAssertEqual(running.operationID, failed.operationID)
        guard queue.jobs.count == 1 else { return XCTFail("Expected one synthetic pipeline job") }
        await queue.runNext()
        XCTAssertEqual(process.requests, 1)
        XCTAssertEqual(publishedStages.last, .done)
        XCTAssertEqual(session.stage, .done)
        XCTAssertFalse(session.isRunning)
        XCTAssertFalse(try XCTUnwrap(NativeCLIStatusConfigReader.read(library: handle, id: config.slug).installPending))
        XCTAssertTrue(fm.fileExists(atPath: bundle.appendingPathComponent(HvfWindowsInstallRequest.doneFileName).path))
        XCTAssertNil(library.windowsInstallSessions.record(for: config.slug))
        XCTAssertEqual(NativeRuntimeFileIdentity(directoryAt: config.bundlePath), retryIdentity)

        let status = try ask()
        let cancel = try ask(.installCancel)
        XCTAssertEqual(status.disposition, .status)
        XCTAssertEqual(status.observation?.phase, .done)
        XCTAssertEqual(status.observation?.operationID, running.operationID)
        XCTAssertFalse(status.observation?.canCancel ?? false)
        XCTAssertEqual(cancel.refusal, .cancellationUnavailable)
    }
}
