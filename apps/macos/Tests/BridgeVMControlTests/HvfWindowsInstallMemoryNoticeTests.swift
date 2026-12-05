import Foundation
import XCTest
@testable import BridgeVMControl

/// A Windows install boots its own VM for about half an hour. Its memory was never reported, so a VM and an
/// install together could use more than the Mac has with no word on either.
@MainActor
final class HvfWindowsInstallMemoryNoticeTests: XCTestCase {
    private final class Probe: HvfWindowsInstallProcessRunning {
        var seen: [(script: String, memoryMiB: Int?)] = []
        var memory: @MainActor () -> Int? = { nil }
        func reset() {}
        func cancel() {}
        func run(plan: HvfWindowsInstallPlan, arguments: [String], environment: [String: String],
                 progressLog: URL?, output: @escaping (String) -> Void) async -> Bool {
            let script = arguments.first { $0.hasPrefix("scripts/") } ?? ""
            seen.append((script, await MainActor.run { memory() }))
            return true
        }
    }

    func testTheInstallVMsMemoryCountsWhileItRuns() async throws {
        let plan = HvfWindowsInstallTestSupport.plan()
        defer { try? FileManager.default.removeItem(at: plan.repoRoot) }
        try FileManager.default.createDirectory(atPath: plan.bundlePath + "/metadata", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: plan.sourceImagePath).deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let probe = Probe()
        let execution = HvfWindowsInstallExecution(process: probe, verifySource: { _ in true },
            prepareMedia: { plan in
                try FileManager.default.createDirectory(atPath: plan.stagingDirectory, withIntermediateDirectories: true)
                try Data("prepared".utf8).write(to: URL(fileURLWithPath: plan.stagingVarsPath))
            }, finalize: { _ in })
        let session = HvfWindowsInstallSession(plan: plan, execution: execution)
        let power = ControlAppPower(api: ControlAppPowerTests.API())
        session.sleepPrevention = power
        probe.memory = { power.runningMemoryMiB[session.sleepPreventionID] }
        session.attemptActive = true
        await session.run()
        let install = try XCTUnwrap(probe.seen.first { $0.script == "scripts/run-hvf-windows-scripted-install.sh" })
        XCTAssertEqual(install.memoryMiB, HvfWindowsInstallPlan.installVMMemoryMiB, "the install VM's memory counts")
        for step in probe.seen where step.script != "scripts/run-hvf-windows-scripted-install.sh" {
            XCTAssertNil(step.memoryMiB, "\(step.script) runs no VM")
        }
        XCTAssertNil(power.runningMemoryMiB[session.sleepPreventionID], "nothing counts once the install VM is gone")
        session.attemptActive = false
    }
}
