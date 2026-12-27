import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfWindowsInstallProgressTests: XCTestCase {
    func testSaveFailureExplainsWhenTryAgainWillRestartSetup() async throws {
        let fixture = try HvfWindowsInstallStagingFixture()
        defer { fixture.remove() }
        try fixture.register()
        let config = try JSONDecoder().decode(VMConfig.self, from: Data(contentsOf: fixture.configURL))
        let queue = HvfWindowsInstallPipelineQueue()
        let process = HvfWindowsInstallCancellationProcess(gate: .init(), heldRequest: 0)
        var saves = 0
        let session = HvfWindowsInstallSession(plan: fixture.plan, validate: { _ in nil }, schedule: queue.enqueue,
            execution: .init(process: process, prepareMedia: { _ in
                _ = try fixture.writeInstallerOutputs(log: Data())
            }, finalize: { _ in
                saves += 1
                if saves == 1 { throw CocoaError(.fileWriteOutOfSpace) }
                try fixture.finalize(crashingAt: 0)
            }))
        session.sleepPrevention = ControlAppPower(api: ControlAppPowerTests.API())
        func card() -> String {
            var text = ""
            dump(HvfWindowsInstallStatusCard(session: session, config: config).body, to: &text)
            return text
        }

        await session.start()?.value
        session.cancel()
        await queue.runNext()
        XCTAssertEqual(session.stage, .cancelled)
        XCTAssertTrue(card().contains("Try Again to start Setup over"))

        await session.start()?.value
        await queue.runNext()
        XCTAssertEqual(session.stage, .failed(WindowsFileFailureFeedback.setupMustRestart))
        XCTAssertFalse(fixture.plan.files.isInterrupted)
        let restart = card()
        XCTAssertFalse(restart.contains("Windows is installed"))
        XCTAssertTrue(restart.contains("Try Again to start Setup over"))

        await session.start()?.value
        XCTAssertEqual(session.stage, .preparingSource)
        await queue.runNext()
        XCTAssertTrue(fixture.plan.files.isInterrupted)
        let resume = card()
        XCTAssertTrue(resume.contains(WindowsFileFailureFeedback.finalization))
        XCTAssertFalse(resume.contains("start Setup over"))

        await session.start()?.value
        XCTAssertEqual(session.stage, .recovering)
        session.cancel()
        await queue.runNext()
        XCTAssertEqual(session.stage, .cancelled)
        XCTAssertTrue(card().contains("Try Again to finish saving"))
    }
}
