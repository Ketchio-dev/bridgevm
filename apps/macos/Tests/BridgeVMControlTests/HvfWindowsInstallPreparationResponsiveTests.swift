import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfWindowsInstallPreparationResponsiveTests: XCTestCase {
    private final class Gate: @unchecked Sendable {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let completed = DispatchSemaphore(value: 0)
        func prepare(_ plan: HvfWindowsInstallPlan) throws {
            entered.signal()
            _ = release.wait(timeout: .now() + 2)
            defer { completed.signal() }
            try FileManager.default.createDirectory(atPath: plan.stagingDirectory, withIntermediateDirectories: true)
            try Data("prepared".utf8).write(to: URL(fileURLWithPath: plan.stagingVarsPath))
        }
    }

    func testAdmissionRevokedDuringPreparationStopsBeforeInstall() async throws {
        let plan = HvfWindowsInstallTestSupport.plan()
        defer { try? FileManager.default.removeItem(at: plan.repoRoot) }
        try FileManager.default.createDirectory(atPath: plan.bundlePath + "/metadata", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: plan.files.setupDisk.deletingLastPathComponent(), withIntermediateDirectories: true)
        let process = HvfWindowsInstallCancellationProcess(gate: HvfWindowsInstallCancellationGate(), heldRequest: 0)
        let execution = HvfWindowsInstallExecution(process: process, prepareMedia: { plan in
                try FileManager.default.createDirectory(atPath: plan.stagingDirectory, withIntermediateDirectories: true)
                try Data("prepared".utf8).write(to: URL(fileURLWithPath: plan.stagingVarsPath))
            }, finalize: { _ in XCTFail("refused preparation must not finalize") })
        let queue = HvfWindowsInstallPipelineQueue()
        let session = HvfWindowsInstallSession(plan: plan, validate: { _ in nil }, schedule: queue.enqueue, execution: execution)
        session.continuationAdmission = { "VM 등록 정보가 변경되었습니다." }
        let start = try XCTUnwrap(session.start())
        await start.value
        let work = try XCTUnwrap(queue.jobs.popLast())
        await work()
        XCTAssertEqual(session.stage, .failed("VM 등록 정보가 변경되었습니다."))
        XCTAssertEqual(process.requests, 1, "the setup disk, not the install")
        XCTAssertFalse(FileManager.default.fileExists(atPath: plan.stagingVarsPath))
    }

    func testPreparationYieldsAndCancellationCleansBeforeInstall() async throws {
        let plan = HvfWindowsInstallTestSupport.plan()
        defer { try? FileManager.default.removeItem(at: plan.repoRoot) }
        try FileManager.default.createDirectory(atPath: plan.bundlePath + "/metadata", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: plan.files.setupDisk.deletingLastPathComponent(), withIntermediateDirectories: true)
        let gate = Gate()
        let processGate = HvfWindowsInstallCancellationGate()
        let process = HvfWindowsInstallCancellationProcess(gate: processGate, heldRequest: 0)
        let execution = HvfWindowsInstallExecution(process: process, prepareMedia: { plan in try await Task.detached { try gate.prepare(plan) }.value }, finalize: { _ in XCTFail("cancelled preparation must not finalize") })
        let queue = HvfWindowsInstallPipelineQueue()
        let session = HvfWindowsInstallSession(plan: plan, validate: { _ in nil }, schedule: queue.enqueue, execution: execution)
        let start = try XCTUnwrap(session.start())
        await start.value
        let prepare = try XCTUnwrap(queue.jobs.popLast())
        let work = Task { await prepare() }
        let entered = await waitOffCooperativePool(gate.entered, seconds: 3)
        XCTAssertTrue(entered)
        XCTAssertEqual(gate.completed.wait(timeout: .now()), .timedOut, "preparation must yield the main actor")
        session.requestTerminationStop()
        XCTAssertTrue(session.cancelled)
        XCTAssertFalse(session.requiresTerminationWait, "preparation remains pre-commit")
        XCTAssertTrue(session.blocksAppTermination, "cleanup retains the reservation")
        gate.release.signal()
        await work.value
        XCTAssertEqual(session.stage, .cancelled)
        XCTAssertEqual(process.requests, 0, "no next-stage process may start")
        XCTAssertFalse(session.blocksAppTermination)
        XCTAssertFalse(FileManager.default.fileExists(atPath: plan.stagingTargetPath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: plan.stagingVarsPath))
        // The existing cleanup contract retains the staging directory and diagnostic evidence.
    }
}
