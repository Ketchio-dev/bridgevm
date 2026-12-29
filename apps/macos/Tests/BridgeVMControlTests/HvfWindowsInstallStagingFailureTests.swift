import Darwin
import Foundation
import XCTest
@testable import BridgeVMControl

/// A fresh attempt that fails before finalization drops its large media, keeps
/// the evidence that explains the failure, and names what the user must repair.
@MainActor
final class HvfWindowsInstallStagingFailureTests: XCTestCase {
    typealias Fixture = HvfWindowsInstallStagingFixture

    /// Drivers the builder refuses (here x64 binaries) were reported as an ISO problem.
    func testUnusableDriverFilesAreNamedInsteadOfTheISO() async throws {
        let f = try Fixture(diskGiB: 1)
        defer { f.remove() }
        let builder = FailingInstaller(output: "BLOCKER[guest-payload-pe]: driver binary is not ARM64: storage/viostor.sys")

        let result = try await runFreshAttempt(f.plan, builder)

        XCTAssertEqual(result.stage, .failed("The driver files for this VM can’t be used (driver binary is not ARM64: storage/viostor.sys). Create a new VM and let BridgeVM download the drivers."))
        XCTAssertEqual(result.replacement, .drivers)
        XCTAssertNil(HvfWindowsInstallSession.unusableDrivers(["BLOCKER[guest-payload-signature-tool]: osslsigncode missing"]),
                     "BridgeVM's own tool is not the user's drivers")
    }

    func testMissingBridgeVMToolsAfterValidationDoNotBlameTheISOOrDrivers() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let queue = HvfWindowsInstallPipelineQueue()
        defer { queue.discard() }
        let builder = FailingInstaller()
        let session = HvfWindowsInstallSession(plan: f.plan, validate: { _ in nil }, schedule: queue.enqueue,
            execution: .init(process: builder, prepareMedia: { _ in }))
        session.sleepPrevention = ControlAppPower(api: ControlAppPowerTests.API())

        for line in ["BLOCKER[guest-tools-missing]: missing BridgeVM asset: bvagent.ps1",
                     "BLOCKER[guest-payload-signature-tool]: catalog verifier must be an absolute regular executable"] {
            builder.outputLine = line
            let attempt = try XCTUnwrap(session.start())
            await attempt.value
            XCTAssertTrue(session.logLines.isEmpty)
            await queue.runNext()
            XCTAssertEqual(session.logLines, [line])
            XCTAssertEqual(session.stage, .failed(WindowsFileFailureFeedback.reinstall))
            XCTAssertNil(session.replacement)
        }

        // After repairing BridgeVM, a failure in the sealed drivers must stand on its own.
        builder.outputLine = "BLOCKER[guest-payload-hash]: SHA-256 mismatch: storage/viostor.sys"
        await session.start()?.value
        await queue.runNext()
        XCTAssertEqual(session.replacement, .drivers)
    }

    func testBadSavedDiskSizeStopsBeforePreparingOrDiscardingMedia() async throws {
        let f = try Fixture(diskGiB: -1)
        defer { f.remove() }
        let previous = try f.writeInstallerOutputs(log: Data())
        let result = try await runFreshAttempt(f.plan, FailingInstaller(), prepare: { _ in XCTFail("No fresh attempt") })
        XCTAssertEqual(result.stage, .failed(HvfWindowsInstallPlan.invalidDiskSize))
        XCTAssertEqual(result.replacement, .installer)
        XCTAssertTrue(HvfWindowsInstallSession.retryIsUseless(HvfWindowsInstallPlan.invalidDiskSize))
        XCTAssertEqual(Fixture.status(previous.target)?.st_size, 4096)
    }

    func testFailedInstallerRunDiscardsStagedMediaAndKeepsItsLog() async throws {
        let f = try Fixture(diskGiB: 1)
        defer { f.remove() }
        let media = try f.media()
        let installer = FailingInstaller()

        let result = try await runFreshAttempt(f.plan, installer)

        // One sentence on screen; the log's path stays in the log lines (Try Again deletes the log).
        XCTAssertEqual(result.stage, .failed(HvfWindowsInstallSession.setupDidNotFinish))
        XCTAssertNil(result.replacement, "A failed Windows Setup can still be retried")
        let log = media.evidence.appendingPathComponent("run.log")
        XCTAssertTrue(result.log.contains("Windows Setup log: \(log.path)"), "\(result.log)")
        XCTAssertEqual(installer.mediaPresentAtRun, [true], "the installer ran without prepared media")
        XCTAssertNil(Fixture.status(media.target), "the failed attempt kept its install target")
        XCTAssertNil(Fixture.status(media.vars), "the failed attempt kept its UEFI vars")
        XCTAssertEqual(try Data(contentsOf: log), FailingInstaller.log)
    }

    /// A full Mac disk paused the install VM, which then sat on "Installing Windows" until the 25-minute
    /// watchdog and failed with the general sentence (the freed target hid the cause).
    func testAFullMacDiskStopsTheInstallAndSaysSo() async throws {
        let f = try Fixture(diskGiB: 1)
        defer { f.remove() }
        XCTAssertTrue(HvfWindowsInstallSession.isProgressLine("BVSTORAGE full errno=28 free=0 path=/"))
        let installer = FailingInstaller(output: "BVSTORAGE full errno=28 free=0 path=/")

        let result = try await runFreshAttempt(f.plan, installer)

        XCTAssertEqual(result.stage, .failed(HvfWindowsInstallSession.diskFullMessage))
        XCTAssertEqual(installer.cancels, 1, "the paused VM is stopped at once")
        let builder = FailingInstaller(output: "BLOCKER[guest-payload-copy]: No space left on device (28)")
        let build = try await runFreshAttempt(f.plan, builder)
        XCTAssertEqual(build.stage, .failed(HvfWindowsInstallSession.diskFullMessage))
        XCTAssertNil(build.replacement, "Running out of space during a driver copy must still allow retry")
    }

    /// Found by matching English text before, so a Mac in another language got the general sentence.
    func testAFullDiskWhilePreparingIsKnownByItsCode() async throws {
        let f = try Fixture(diskGiB: 1)
        defer { f.remove() }
        let full = NSError(domain: NSCocoaErrorDomain, code: 512, userInfo: [
            NSLocalizedDescriptionKey: "디스크 공간이 부족합니다.", NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))])
        let result = try await runFreshAttempt(f.plan, FailingInstaller(), prepare: { _ in throw full })
        XCTAssertEqual(result.stage, .failed(HvfWindowsInstallSession.diskFullMessage))
    }

    /// Only Try Again was offered for files of the VM that are gone, and it failed the same way.
    func testALostISOOffersANewVM() async throws {
        let f = try Fixture(diskGiB: 1)
        defer { f.remove() }
        let failure = HvfWindowsInstallPlan.isoUnreadable + " hint"
        let result = try await runFreshAttempt(f.plan, FailingInstaller(), invalid: failure)
        XCTAssertEqual(result.stage, .failed(failure))
        XCTAssertEqual(result.replacement, .installer)
        XCTAssertFalse(HvfWindowsInstallSession.retryIsUseless(failure))
    }

    func testChangedEditionAllowsRetryAfterRestoringTheOriginalISO() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let builder = FailingInstaller(output: "FAIL: windows-edition-mismatch")
        let result = try await runFreshAttempt(f.plan, builder, prepare: { _ in })
        XCTAssertEqual(result.stage, .failed(HvfWindowsInstallSession.editionMismatch))
        XCTAssertEqual(result.replacement, .installer)
        XCTAssertFalse(HvfWindowsInstallSession.retryIsUseless(HvfWindowsInstallSession.editionMismatch))
    }

    func testISOThatDisappearsAfterValidationStillExplainsHowToRestoreIt() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let builder = FailingInstaller(output: "FAIL: ISO not found: \(f.plan.request.isoPath)")
        let result = try await runFreshAttempt(f.plan, builder, prepare: { _ in })
        XCTAssertEqual(result.stage, .failed(try XCTUnwrap(f.plan.validationError())))
        XCTAssertEqual(result.replacement, .installer)
    }

    func testBundleOrMetadataOthersCanWriteIsRefusedWithThePermissionCause() async throws {
        for relative in ["", "metadata"] {
            let f = try Fixture(diskGiB: 1)
            defer { f.remove() }
            let directory = relative.isEmpty ? f.bundle : f.bundle.appendingPathComponent(relative)
            try FileManager.default.setAttributes([.posixPermissions: 0o775], ofItemAtPath: directory.path)
            let installer = FailingInstaller()

            let result = try await runFreshAttempt(f.plan, installer)

            guard case let .failed(message) = result.stage else { return XCTFail("\(directory.path): stage=\(result.stage)") }
            XCTAssertEqual(installer.mediaPresentAtRun, [], directory.path)
            XCTAssertEqual(message, WindowsFileFailureFeedback.preparation)
            XCTAssertTrue(result.log.contains { $0.contains("The installation folder must be owned by the current user and writable only by that user: \(directory.path)") }, "permission cause must remain in diagnostics")
            XCTAssertFalse(message.contains("symbolic link"), message)
        }
    }

    func testAnX64ISOIsNamedInsteadOfTheGeneralSetupFilesSentence() async throws {
        let f = try Fixture(diskGiB: 1)
        defer { f.remove() }
        let builder = FailingInstaller(output: "FAIL: not-arm64-iso: the ISO has no efi/boot/bootaa64.efi, so it is not Windows for Arm")

        let result = try await runFreshAttempt(f.plan, builder)

        XCTAssertEqual(result.stage, .failed(HvfWindowsInstallSession.notArm64ISO))
        XCTAssertEqual(result.replacement, .installer)
    }

    /// The Mac stayed free to idle-sleep through a half-hour install, which froze it when unattended.
    func testAnAttemptKeepsTheMacAwakeUntilItEnds() async throws {
        let f = try Fixture(diskGiB: 1)
        defer { f.remove() }
        let power = ControlAppPower(api: ControlAppPowerTests.API())
        _ = try await runFreshAttempt(f.plan, FailingInstaller(), configure: { session in
            session.sleepPrevention = power
            return { XCTAssertTrue(power.held, "held while the attempt runs") }
        })
        XCTAssertFalse(power.held, "released when it ends")
    }

    private func runFreshAttempt(
        _ plan: HvfWindowsInstallPlan, _ installer: FailingInstaller,
        invalid: String? = nil, prepare: ((HvfWindowsInstallPlan) async throws -> Void)? = nil,
        configure: (HvfWindowsInstallSession) -> (() -> Void) = { _ in {} }
    ) async throws -> (stage: HvfWindowsInstallStage, log: [String], replacement: HvfWindowsInstallSession.Replacement?) {
        let queue = HvfWindowsInstallPipelineQueue()
        defer { queue.discard() }
        let session = HvfWindowsInstallSession(plan: plan, validate: { _ in invalid }, schedule: queue.enqueue,
            execution: HvfWindowsInstallExecution(process: installer, prepareMedia: prepare))
        let whileRunning = configure(session)
        let acknowledgment = try XCTUnwrap(session.start())
        whileRunning()
        await acknowledgment.value
        if !queue.jobs.isEmpty { await queue.runNext() }
        return (session.stage, session.logLines, session.replacement)
    }
}

/// Writes run.log where the scripted install does, then exits non-zero.
@MainActor
private final class FailingInstaller: HvfWindowsInstallProcessRunning {
    static let log = Data("BVINSTALL synthetic failure\n".utf8)
    private(set) var mediaPresentAtRun: [Bool] = []
    /// A line the failing command prints first, as the source builder does.
    var outputLine: String?
    init(output: String? = nil) { outputLine = output }
    private(set) var cancels = 0
    func reset() {}
    func cancel() { cancels += 1 }
    func run(plan: HvfWindowsInstallPlan, arguments: [String], environment: [String: String],
             progressLog: URL?, output: @escaping (String) -> Void) async -> Bool {
        if let outputLine { output(outputLine); return false }
        if arguments.last == "scripts/build-hvf-windows-scripted-source.sh" { return true }
        let value = { (flag: String) in arguments.firstIndex(of: flag).map { arguments[$0 + 1] } ?? "" }
        mediaPresentAtRun.append([value("--target"), value("--vars")].allSatisfy { FileManager.default.fileExists(atPath: $0) })
        try? Self.log.write(to: URL(fileURLWithPath: value("--evidence-dir")).appendingPathComponent("run.log"))
        return false
    }
}
