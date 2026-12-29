import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfWindowsInstallCancellationTests: XCTestCase {
    func testCancellingBeforeOrDuringTheSetupDiskBuildRunsNothingMoreAndDropsTheMedia() async throws {
        for (boundary, requests) in [(HvfWindowsInstallCancellationFixture.Boundary.media, 0), (.source, 1)] {
            let fixture = try HvfWindowsInstallCancellationFixture(boundary: boundary)
            defer { fixture.clean() }
            try await fixture.whilePaused { fixture.cancelAndAssertReserved($0) }
            fixture.assertCancelled()
            XCTAssertEqual(fixture.process.requests, requests)
            for file in [fixture.plan.files.setupDisk, fixture.plan.files.stagedDisk, fixture.plan.files.stagedVars] {
                XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), file.lastPathComponent)
            }
        }
    }

    func testSuccessfulInstallProcessAcknowledgmentCannotFinalizeCancelledMedia() async throws {
        let fixture = try HvfWindowsInstallCancellationFixture(boundary: .install)
        defer { fixture.clean() }
        try await fixture.whilePaused { session in
            XCTAssertEqual(fixture.prepares, 1)
            fixture.cancelAndAssertReserved(session)
        }
        fixture.assertCancelled()
        XCTAssertEqual(fixture.process.requests, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.plan.stagingTargetPath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.plan.stagingVarsPath))
        let retry = try XCTUnwrap(fixture.session.start())
        await retry.value
        XCTAssertEqual(fixture.session.stage, .preparingSource)
        XCTAssertEqual(fixture.process.resets, 2)
        XCTAssertEqual(fixture.queue.jobs.count, 1)
        fixture.session.cancel()
        await fixture.queue.runNext()
        XCTAssertEqual(fixture.session.stage, .cancelled)
        XCTAssertEqual(fixture.process.requests, 2)
    }

    func testReplacementBundleStopsTheNextSetupStepEvenWithoutCancellation() async throws {
        for (boundary, requests) in [(HvfWindowsInstallCancellationFixture.Boundary.media, 0), (.source, 1)] {
            let fixture = try HvfWindowsInstallCancellationFixture(boundary: boundary)
            defer { fixture.clean() }
            let files = fixture.plan.files
            try await fixture.whilePaused { _ in
                let original = fixture.plan.repoRoot.appendingPathComponent("original")
                try FileManager.default.moveItem(at: files.bundle, to: original)
                try FileManager.default.createDirectory(at: files.staging, withIntermediateDirectories: true)
                try fixture.sentinel.write(to: files.stagedDisk)
            }
            XCTAssertEqual(fixture.process.requests, requests)
            XCTAssertEqual(fixture.finalizations, 0)
            XCTAssertEqual(try Data(contentsOf: files.stagedDisk), fixture.sentinel)
        }
    }

    func testCancelPreservesStagedMediaInAReplacementBundle() async throws {
        let fixture = try HvfWindowsInstallCancellationFixture(boundary: .install)
        defer { fixture.clean() }
        let files = fixture.plan.files
        try await fixture.whilePaused { session in
            let original = fixture.plan.repoRoot.appendingPathComponent("original")
            try FileManager.default.moveItem(at: files.bundle, to: original)
            try FileManager.default.createDirectory(at: files.staging, withIntermediateDirectories: true)
            for file in [files.stagedDisk, files.stagedVars] { try fixture.sentinel.write(to: file) }
            fixture.cancelAndAssertReserved(session)
        }
        fixture.assertCancelled()
        for file in [files.stagedDisk, files.stagedVars] {
            XCTAssertEqual(try Data(contentsOf: file), fixture.sentinel)
        }
    }

    func testCancelPreservesAnInstallationNowWaitingToBeSaved() async throws {
        let fixture = try HvfWindowsInstallCancellationFixture(boundary: .install)
        defer { fixture.clean() }
        let files = fixture.plan.files
        try await fixture.whilePaused { session in
            try Data().write(to: files.installed)
            fixture.cancelAndAssertReserved(session)
        }
        fixture.assertCancelled()
        XCTAssertEqual(try Data(contentsOf: files.stagedDisk), fixture.sentinel)
        XCTAssertEqual(try Data(contentsOf: files.stagedVars), Data("owned-prepared-vars".utf8))
    }

    func testCancelDoesNotChangeIdleOrFailedSession() async throws {
        let queue = HvfWindowsInstallPipelineQueue()
        defer { queue.discard() }
        let session = HvfWindowsInstallSession(plan: HvfWindowsInstallTestSupport.plan(),
            validate: { _ in "owned validation refusal" }, schedule: queue.enqueue)
        session.cancel()
        XCTAssertEqual(session.stage, .idle)
        XCTAssertTrue(session.logLines.isEmpty)
        let acknowledgment = try XCTUnwrap(session.start())
        await acknowledgment.value
        let lines = session.logLines
        session.cancel()
        XCTAssertEqual(session.stage, .failed("owned validation refusal"))
        XCTAssertEqual(session.logLines, lines)
        XCTAssertTrue(queue.jobs.isEmpty)
    }

    func testNativeProcessCancellationLatchRefusesLaunchUntilReset() async throws {
        let plan = HvfWindowsInstallTestSupport.plan()
        try FileManager.default.createDirectory(at: plan.repoRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: plan.repoRoot) }
        let marker = plan.repoRoot.appendingPathComponent("owned-process-marker")
        let process = HvfWindowsInstallProcess()
        var lines: [String] = []
        process.cancel()
        let refused = await process.run(plan: plan, arguments: ["/usr/bin/touch", marker.path],
            environment: [:], progressLog: nil, output: { lines.append($0) })
        XCTAssertFalse(refused)
        XCTAssertTrue(lines.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        process.reset()
        let accepted = await process.run(plan: plan, arguments: ["/usr/bin/true"],
            environment: [:], progressLog: nil, output: { lines.append($0) })
        XCTAssertTrue(accepted, "An explicit new-attempt reset must admit an ordinary deterministic helper")
        XCTAssertEqual(lines, ["$ /usr/bin/true"])
    }
}
