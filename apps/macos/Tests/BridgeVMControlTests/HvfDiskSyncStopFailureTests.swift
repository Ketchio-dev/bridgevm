import Foundation
import XCTest
@testable import BridgeVMControl

final class HvfDiskSyncStopFailureTests: XCTestCase {
    @MainActor
    func testFailedFinalPersistenceDoesNotReadAsNormalStop() async throws {
        let f = try HvfOwnedRuntimeControllerTests.Fixture()
        defer { f.clean() }
        let session = HvfEngineSession(config: f.base.config, repoRoot: f.base.root) { _ in false }
        session.ownedController = f.controller
        f.controller.receive(.message(try f.event("ready", sequence: 1)))
        let ticket = try f.stop()
        let complete = try f.event("complete-not-admitted", sequence: 2, success: true)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(complete)) as? [String: Any])
        var payload = try XCTUnwrap(object["complete"] as? [String: Any])
        payload["outcome"] = "failed"
        payload["failureCode"] = "helperFailed"
        object["complete"] = payload
        let failed = try JSONDecoder().decode(HvfOwnedRuntimeEvent.self,
            from: JSONSerialization.data(withJSONObject: object))
        f.controller.receive(.message(failed))
        try await f.exit()
        f.controller.receive(.eof)
        XCTAssertEqual(ticket.observation.failure, .cleanupFailed)
        XCTAssertFalse(ticket.observation.isComplete)
        XCTAssertNil(session.runtimeSupervisionFailureText,
            "helperFailed alone says nothing about storage")
        let start = HvfGUIStartOperation(configuration: f.base.config)
        start.finish(.failed(.processLaunch, "specific start failure"))
        session.guiStartOperation = start
        XCTAssertNil(session.runtimeSupervisionFailureText, "must not mask the specific start failure")
        let startText = try XCTUnwrap(session.guiStartFailureText)
        XCTAssertTrue(startText.contains("specific start failure"))
        session.guiStartOperation = nil
        for event in BvAgentEvent.parse(lines: ["BVSTORAGE final-save-failed"]) { session.handle(event) }
        XCTAssertEqual(session.runtimeSupervisionFailureText,
            "BridgeVM couldn’t finish saving the Windows disk at shutdown. Check your Mac’s free space and drive connection.")
        session.guiStartOperation = start
        XCTAssertNil(session.runtimeSupervisionFailureText, "even a storage event cannot mask a specific startup error")
        session.guiStartOperation = nil
        session.resetObservedRuntimeState(clearEvents: true)
        XCTAssertNil(session.runtimeSupervisionFailureText, "a new run clears the storage cause")
    }

    /// A VM process that crashes or is killed (or a disk still in use) ends the run with a failure
    /// code and no Stop: that is not "Windows has shut down.".
    @MainActor
    func testARunThatFailsByItselfSaysSo() async throws {
        for (code, text) in [("helperFailed", "Windows stopped unexpectedly. You can start it again."),
                             ("mediaAdmissionFailed", "Windows couldn’t start because another process is still using this VM’s disk. Wait a minute, then start it again."),
                             (nil, nil)] as [(String?, String?)] {
            let f = try HvfOwnedRuntimeControllerTests.Fixture()
            defer { f.clean() }
            let session = HvfEngineSession(config: f.base.config, repoRoot: f.base.root) { _ in false }
            session.ownedController = f.controller
            f.controller.receive(.message(try f.event("ready", sequence: 1)))
            let finished = try f.event("complete-not-admitted", sequence: 2, success: true)
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(finished)) as? [String: Any])
            var payload = try XCTUnwrap(object["complete"] as? [String: Any])
            if let code { payload["outcome"] = "failed"; payload["failureCode"] = code }
            object["complete"] = payload
            f.controller.receive(.message(try JSONDecoder().decode(HvfOwnedRuntimeEvent.self,
                from: JSONSerialization.data(withJSONObject: object))))
            try await f.exit()
            f.controller.receive(.eof)
            XCTAssertTrue(f.controller.teardownConfirmed)
            XCTAssertEqual(session.runtimeFailureText, text, code ?? "a normal end")
        }
    }

    @MainActor
    func testFailedStartReceiptKeepsSpecificStartSentence() throws {
        let f = try HvfOwnedRuntimeControllerTests.Fixture()
        defer { f.clean() }
        let session = HvfEngineSession(config: f.base.config, repoRoot: f.base.root) { _ in false }
        session.ownedController = f.controller
        f.controller.receive(.message(try f.event("complete-not-admitted", sequence: 1)))
        let start = HvfGUIStartOperation(configuration: f.base.config)
        start.finish(.failed(.processLaunch, "disk in use"))
        session.guiStartOperation = start
        XCTAssertNotNil(f.controller.ledger.complete?.failureCode)
        XCTAssertNil(session.runtimeSupervisionFailureText)
        let startText = try XCTUnwrap(session.guiStartFailureText)
        XCTAssertTrue(startText.contains("disk in use"))
    }

    @MainActor
    func testFinalSaveDiagnosticDoesNotMaskRunnerDeath() async throws {
        let f = try HvfOwnedRuntimeControllerTests.Fixture()
        defer { f.clean() }
        let session = HvfEngineSession(config: f.base.config, repoRoot: f.base.root) { _ in false }
        session.ownedController = f.controller
        session.handle(.diskFinalSaveFailed)
        try await f.exit()
        XCTAssertTrue(session.runnerDiedWithoutCleanup)
        XCTAssertFalse(session.blocksAppTermination, "Quit has no runner left to wait for")
        XCTAssertNil(session.runtimeSupervisionFailureText)
        XCTAssertEqual(session.guiStartFailureText, "Windows stopped unexpectedly, so wait a moment before starting it again.")
    }

    /// The final drain continues a command opened by a regular poll. Only diagnostics outside
    /// the guest command should survive; starting a second parser would report a false save failure.
    @MainActor
    func testStopContinuesTheOpenCommandBeforeReadingHostDiagnostics() throws {
        let f = try HvfOwnedRuntimeControllerTests.Fixture()
        defer { f.clean() }
        let session = HvfEngineSession(config: f.base.config, repoRoot: f.base.root) { _ in false }
        let log = session.config.runLogURL
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("BVAGENT CMD guest-program exit=0\n".utf8).write(to: log)
        session.poll()
        let file = try FileHandle(forWritingTo: log)
        try file.seekToEnd()
        try file.write(contentsOf: Data("BVSTORAGE final-save-failed\nBVAGENT END guest-program\nBVSTORAGE durability-failed\n".utf8))
        try file.close()
        session.markStopped()
        XCTAssertFalse(session.diskSyncNotice.finalSaveFailed)
        XCTAssertTrue(session.diskSyncNotice.isVisible)
    }

    @MainActor
    func testStopDrainsPastAChunkWithoutACompleteLine() throws {
        let f = try HvfOwnedRuntimeControllerTests.Fixture()
        defer { f.clean() }
        let session = HvfEngineSession(config: f.base.config, repoRoot: f.base.root) { _ in false }
        let log = URL(fileURLWithPath: f.base.config.evidenceDir).appendingPathComponent("run.log")
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        var data = Data(repeating: 120, count: 1_100_000)
        data.append(Data("\nBVSTORAGE final-save-failed\n".utf8))
        try data.write(to: log)
        session.markStopped()
        XCTAssertTrue(session.diskSyncNotice.finalSaveFailed,
            "a partial line advances the reader but must not end the final drain")
    }

    @MainActor
    func testStopDrainsFinalStorageDiagnosticBeforePollingEnds() throws {
        let f = try HvfOwnedRuntimeControllerTests.Fixture()
        defer { f.clean() }
        let session = HvfEngineSession(config: f.base.config, repoRoot: f.base.root) { _ in false }
        let log = URL(fileURLWithPath: f.base.config.evidenceDir).appendingPathComponent("run.log")
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("BVSTORAGE final-save-failed\n".utf8).write(to: log)
        session.markStopped()
        XCTAssertTrue(session.diskSyncNotice.finalSaveFailed)
        XCTAssertNotNil(session.runtimeSupervisionFailureText)
    }
}
