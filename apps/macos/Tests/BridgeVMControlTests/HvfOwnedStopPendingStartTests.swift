import Foundation
import XCTest
@testable import BridgeVMControl

/// Actual native CLI, owner and runner: a completed stop must not hide a newer pending start.
@MainActor
final class HvfOwnedStopPendingStartTests: XCTestCase {
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock(); private var released = false
        var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return released }
        func open() { lock.lock(); released = true; lock.unlock() }
    }

    func testCompletedStopRecordDoesNotAnswerFreshStopWhileNewStartIsPending() async throws {
        let runner = try HvfOwnedStartRunnerFixture()
        let fixture: HvfOwnedStartCLIFixture
        do { fixture = try HvfOwnedStartCLIFixture(runner: runner) }
        catch { await runner.clean(); throw error }
        let gate = Gate()
        do {
            let (startExit, started) = try await fixture.command("start", pairedRust: false)
            XCTAssertEqual(startExit, 0, "\(started)")
            try await runner.awaitChildren()
            let (stopExit, stopped) = try await fixture.command("stop", pairedRust: false)
            XCTAssertEqual(stopExit, 0, "\(stopped)")
            let firstOperation = try XCTUnwrap(stopped["operationID"] as? String)
            let (repeatExit, repeated) = try await fixture.command("stop", pairedRust: false)
            XCTAssertEqual(repeatExit, 0, "Retained completed run still answers a fresh stop: \(repeated)")
            XCTAssertEqual(repeated["operationID"] as? String, firstOperation)

            let session = try XCTUnwrap(runner.session)
            session.guiStartWorker = { _ in
                while !gate.isOpen { try? await Task.sleep(nanoseconds: 5_000_000) }
                return .init(result: .failed(.processLaunch, "gated fixture start"))
            }
            guard case .accepted = fixture.model.requestCLIStart(vmID: runner.config.slug) else { return XCTFail("start refused") }
            XCTAssertTrue(session.hasPendingGUIStart)

            let (pendingExit, pending) = try await fixture.command("stop", pairedRust: false)
            XCTAssertEqual(pendingExit, 1, "Stop must not report run 1 cleanup while a new start is pending: \(pending)")
            XCTAssertEqual(pending["complete"] as? Bool, false)
            XCTAssertEqual(pending["unavailableReason"] as? String, NativeRuntimeStopRefused.startPending.reason)
            XCTAssertTrue(session.hasPendingGUIStart, "A refused stop must not disturb the pending start")

            gate.open()
            let deadline = ProcessInfo.processInfo.systemUptime + 5
            while session.hasPendingGUIStart, ProcessInfo.processInfo.systemUptime < deadline {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertFalse(session.hasPendingGUIStart)
            let (afterExit, after) = try await fixture.command("stop", pairedRust: false)
            XCTAssertEqual(afterExit, 0, "Unspawned failed start leaves run 1 as the retained state: \(after)")
            XCTAssertEqual(after["operationID"] as? String, firstOperation)
            XCTAssertEqual(runner.effects.snapshot.launches, 1)
            await fixture.close()
        } catch { gate.open(); await fixture.close(); throw error }
    }
}
