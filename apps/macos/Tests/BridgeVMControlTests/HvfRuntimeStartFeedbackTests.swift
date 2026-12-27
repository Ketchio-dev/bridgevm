import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfRuntimeStartFeedbackTests: XCTestCase {
    /// A start's failure is the readiness sentence word for word, so the app, the CLI's start and
    /// `bridgevm app readiness` say the same, and the button fits it.
    func testABlockedStartShowsTheReadinessSentenceAndItsButton() throws {
        let f = try HvfOwnedRuntimeFixture()
        defer { f.clean() }
        let session = f.session()
        func start(_ change: (inout HvfEngineConfig) -> Void) throws -> (String, HvfStartRemedy?) {
            var config = f.config
            change(&config)
            let summary = try XCTUnwrap(config.readiness(repoRoot: f.root).launchBlockers.first?.summary)
            var log: [String] = []
            let ticket = HvfGUIStartOperation(configuration: config)
            session.guiStartOperation = ticket
            ticket.finish(try XCTUnwrap(HvfRuntimeLaunchReadiness.failure(config: config, repoRoot: f.root) { log.append($0) }))
            XCTAssertEqual(session.guiStartFailureText, summary)
            XCTAssertFalse(log.isEmpty, "the code stays in the log")
            for term in ["vTPM", "UEFI", "swtpm", "probe", "RAM", "watchdog"] { XCTAssertFalse(summary.contains(term), summary) }
            return (summary, session.startRemedy)
        }
        let memory = try start { $0.ramMiB = 128 }
        XCTAssertEqual(memory.0, "This VM’s memory is set to 128 MB. In Settings, choose 1 GB to 64 GB.")
        XCTAssertEqual(memory.1, .settings)
        XCTAssertEqual(try start { $0.shareHostDir = "/Users"; $0.shareGuestDir = nil }.1, .settings)
        XCTAssertEqual(try start { $0.targetDiskPath += ".gone"; $0.ramMiB = 128 }.1, .finder)
        XCTAssertEqual(try start { $0.ctlFilePath = $0.targetDiskPath }.1, .advanced)
    }

    /// Restoring the login keychain was the only advice for a missing key; BridgeVM's own recovery is in Advanced Controls.
    func testAMissingTPMKeyPointsToItsRecovery() {
        let failure = HvfRuntimeStartOutcome.failed(.keyUnusable, "The Keychain key for this vTPM is missing.")
        XCTAssertTrue(failure.failureText?.contains("TPM recovery package") == true)
        XCTAssertEqual(HvfStartRemedy(.keyUnusable), .advanced)
    }

    /// A TPM that did not open read as "Windows stopped unexpectedly. You can start it again."
    func testATPMThatDoesNotOpenSaysSo() throws {
        let f = try HvfOwnedRuntimeFixture()
        defer { f.clean() }
        let session = f.session()
        let line = "BVTPM failed: TPM state: the key does not match, or the file is damaged"
        session.handle(.unknown(line))
        XCTAssertEqual(session.runtimeFailureText, HvfRuntimeStartOutcome.tpmFailed)
        XCTAssertEqual(session.startRemedy, .advanced)

        // The run can end before the first poll reads the line.
        session.startRefusal = nil
        let log = session.config.runLogURL
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((line + "\n").utf8).write(to: log)
        session.connectionState = .booting
        session.markStopped()
        XCTAssertEqual(session.runtimeFailureText, HvfRuntimeStartOutcome.tpmFailed)
        XCTAssertEqual(session.startRemedy, .advanced)
    }

    private struct RefusingKeychain: VTPMStateKeyProviding {
        let status: OSStatus
        func stateKey(for stableVMID: String, allowCreation: Bool) throws -> Data {
            throw VTPMStateSecurityError.keychainRead(status)
        }
    }

    /// A locked keychain (-25308) asks for an unlock; Deny (-25293) or Cancel (-128) on the macOS
    /// password prompt after an app update means the keychain is unlocked but access was refused.
    func testKeychainFailureIsActionableAndStatusStaysInDiagnosticLog() async throws {
        let unlock = "Your login keychain is locked, so BridgeVM can’t read this VM’s TPM key. Unlock it in Keychain Access, then start Windows again."
        let allow = "BridgeVM needs permission to use this VM’s TPM key. Start Windows again, enter your Mac password and choose Always Allow."
        for (status, sentence) in [(OSStatus(-25308), unlock), (-25293, allow), (-128, allow)] {
            let f = try HvfGUIStartFixture(encrypted: true)
            let config = f.base.config
            let root = f.root
            f.session.guiStartWorker = { input in
                await HvfGUIStartWorker.run(.init(config: config, repoRoot: root, policy: input.policy,
                    keyProvider: RefusingKeychain(status: status), processIsRunning: { _ in false },
                    launch: { _ in XCTFail("key refusal must prevent launch") },
                    effectAdmission: input.effectAdmission, permit: input.permit))
            }
            let ticket = try f.start()
            try await f.wait { !ticket.workerPending }
            XCTAssertEqual(f.session.guiStartFailureText, sentence, "OSStatus \(status)")
            XCTAssertFalse(f.session.guiStartFailureText?.contains("OSStatus") ?? true)
            XCTAssertTrue(f.session.events.contains { event in
                if case let .unknown(line) = event { return line.contains("keyAccess") && line.contains("\(status)") }
                return false
            })
            XCTAssertEqual(f.effects.snapshot.launches, 0)
            await f.clean()
        }
    }

    func testPreparationFailureIsActionableAndRawDetailStaysInDiagnosticLog() async throws {
        let f = try HvfGUIStartFixture()
        try FileManager.default.createDirectory(atPath: f.base.config.ctlFilePath, withIntermediateDirectories: true)
        let ticket = try f.start()
        try await f.wait { !ticket.workerPending }
        XCTAssertEqual(f.session.guiStartFailureText,
            "BridgeVM couldn’t write to this VM’s folder. Check that its drive has free space and that you can change the folder, then start Windows again.")
        XCTAssertFalse(f.session.guiStartFailureText?.contains("control path") ?? true)
        XCTAssertTrue(f.session.events.contains { event in
            if case let .unknown(line) = event { return line.contains("preparation") && line.contains("control path is not a regular file") }
            return false
        })
        XCTAssertEqual(f.effects.snapshot.launches, 0)
        await f.clean()
    }
}
