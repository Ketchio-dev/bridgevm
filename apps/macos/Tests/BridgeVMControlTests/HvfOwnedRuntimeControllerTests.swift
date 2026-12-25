import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfOwnedRuntimeControllerTests: XCTestCase {
    /// The lines hvf-runner writes (the Rust side is runners/hvf-runner/tests/owned_run.rs), through the pipes.
    func testTheChannelGivesTheKeyThenAStopAndReadsTheRunnersLines() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("owned-channel-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", """
            head -c 32 > "$0"; echo '{"ready":{}}'; echo '{"helperStarted":{"pid":12,"generation":3}}{'; echo '{"later":{}}'
            printf '{"helperStarted":'; sleep 0.05; echo '{"pid":12,"generation":3}}'; echo '{"helperReaped":{}}'
            read -r word; echo "{\\"complete\\":{\\"failure\\":\\"$word\\"}}"; echo '{"complete":{"failure":null}}'
            """, root.path]
        let channel = HvfOwnedRuntimeChannel(attachedTo: process)
        try process.run()
        let key = Data(0..<32)
        var events: [HvfOwnedRunEvent] = []
        for await event in channel.start(key: key) {
            events.append(event)
            if event == .helperReaped { channel.sendStop() }
        }
        XCTAssertEqual(events, [.ready, .helperStarted(pid: 12, generation: 3), .helperReaped,
                                .complete(failure: "stop"), .complete(failure: nil)])
        XCTAssertEqual(try Data(contentsOf: root), key)
    }

    final class Clock { var value: TimeInterval = 100 }

    /// Only the shell is real; the tests say what the runner would.
    @MainActor final class Fixture {
        let base: HvfOwnedRuntimeFixture
        let process = Process(), gate = Pipe(), clock = Clock()
        let controller: HvfOwnedRunController
        /// `inputFile`: the evidence folder with an empty `input.ctl`, as prepare leaves it (then a power button
        /// press reaches it).
        init(inputFile: Bool = false) throws {
            base = try HvfOwnedRuntimeFixture()
            try Data().write(to: URL(fileURLWithPath: base.config.ctlFilePath))
            if inputFile {
                let evidence = URL(fileURLWithPath: base.config.evidenceDir, isDirectory: true)
                try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
                try Data().write(to: evidence.appendingPathComponent("input.ctl"))
            }
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", "read value; exit 7"]
            process.standardInput = gate; process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            let clock = clock
            controller = HvfOwnedRunController(Self.spawn(base.config, process), now: { clock.value })
        }
        private static func spawn(_ config: HvfEngineConfig, _ process: Process, token: UUID = UUID()) -> HvfOwnedRuntimeSpawn {
            .init(process: process, channel: HvfOwnedRuntimeChannel(attachedTo: Process()), config: config, key: nil, token: token)
        }
        /// This run, as if it had been launched with another configuration.
        func spawn(_ config: HvfEngineConfig) -> HvfOwnedRuntimeSpawn {
            Self.spawn(config, process, token: controller.identity.token)
        }
        /// Makes this run the session's own, as a finished start does.
        func bind(_ session: HvfEngineSession) {
            session.process = process; session.ownedController = controller
            session.ownedProcessIdentity = controller.identity
            controller.onChange = { [weak session, token = controller.identity.token] in
                session?.ownedRuntimeChanged(token: token)
            }
            session.connectionState = .booting
        }
        func exit() async throws {
            try gate.fileHandleForWriting.close()
            let deadline = ProcessInfo.processInfo.systemUptime + 2
            while process.isRunning, ProcessInfo.processInfo.systemUptime < deadline {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            XCTAssertFalse(process.isRunning)
            controller.tick()
        }
        func clean() {
            try? gate.fileHandleForWriting.close(); process.waitUntilExit()
            controller.closeOwnerChannel(); base.clean()
        }
        func stop() throws -> HvfOwnedStopOperation {
            guard case let .accepted(ticket) = controller.requestStop(target: controller.identity, operationID: UUID()) else {
                throw CocoaError(.executableRuntimeMismatch)
            }
            return ticket
        }
    }

    /// Shut Down while Windows was already restarting: the request went to the boot that ended, and the new
    /// boot waits at the sign-in screen, where Guest Tools doesn't start. The power button is pressed once that
    /// boot has gone the agent's start time without Guest Tools, as for a Stop without the agent; before, the
    /// Stop only waited out its 3-minute grace.
    func testAHeldStopPressesThePowerButtonWhenARestartLeavesWindowsWithoutGuestTools() throws {
        let f = try Fixture(); defer { f.clean() }
        f.controller.receive(.ready)
        f.controller.guestServiceReady()
        guard case .accepted = f.controller.requestStop(target: f.controller.identity, operationID: UUID(),
            pressPowerButton: { XCTFail("Guest Tools was ready"); return false })
        else { return XCTFail("stop refused") }
        f.controller.guestServiceLost() // the reset record: Windows restarted instead
        var presses = 0
        f.clock.value += 60
        f.controller.guestAgentSilence(false) { presses += 1; return true }
        XCTAssertEqual(presses, 0, "Windows is still starting")
        f.clock.value += 60
        f.controller.guestAgentSilence(false) { presses += 1; return true }
        f.controller.guestAgentSilence(false) { presses += 1; return true }
        XCTAssertTrue(f.controller.waitsForGuestShutdown)
        XCTAssertEqual(presses, 1)
        XCTAssertEqual(f.controller.guestStopWait, .windowsClosingApps)
    }

    func testAStopIsCompleteOnceTheRunnerHasSaidSoAndExited() async throws {
        let f = try Fixture(); defer { f.clean() }
        f.controller.receive(.ready)
        let ticket = try f.stop()
        f.controller.receive(.complete(failure: nil))
        XCTAssertEqual(ticket.observation.phase, .awaitingRunnerExit)
        XCTAssertTrue(f.controller.mayHaveOwnedWork)
        try await f.exit()
        XCTAssertTrue(ticket.observation.isComplete)
        XCTAssertFalse(f.controller.mayHaveOwnedWork)
        XCTAssertEqual(ticket.observation.runnerExit?.status, 7, "Cleanup proof does not mean runner exit zero")
    }


    func testPreReadyCancellationIsBoundedAndRepeatedStopReturnsSameTicket() throws {
        let f = try Fixture(); defer { f.clean() }
        let first = try f.stop()
        guard case let .existing(second) = f.controller.requestStop(target: f.controller.identity, operationID: UUID()) else {
            return XCTFail("Expected durable admission")
        }
        XCTAssertTrue(first === second)
        XCTAssertEqual(first.observation.phase, .cancelling)
        XCTAssertEqual(first.observation.deadlineUptime, 112)
        let wrong = HvfOwnedRuntimeIdentity(token: UUID(), processID: f.process.processIdentifier)
        guard case .refused(.targetMismatch) = f.controller.requestStop(target: wrong, operationID: first.operationID) else {
            return XCTFail("Wrong target must not control the retained run")
        }
    }

    func testExitWithoutCompleteNeverProducesStoppedProof() async throws {
        let f = try Fixture(); defer { f.clean() }
        let ticket = try f.stop()
        try await f.exit(); f.controller.outputDidEnd()
        XCTAssertEqual(ticket.observation.failure, .runnerExitedWithoutComplete)
        XCTAssertTrue(f.controller.mayHaveOwnedWork)
    }


    func testMissedDeadlineRemainsFailedAfterLateValidCleanup() async throws {
        let f = try Fixture(); defer { f.clean() }
        f.controller.receive(.ready)
        let ticket = try f.stop()
        f.clock.value = 100_000; f.controller.tick()
        XCTAssertEqual(ticket.observation.phase, .guestGrace, "Windows may be installing updates: only a Force Stop ends it")
        XCTAssertEqual(f.controller.requestForceStop(try XCTUnwrap(f.controller.forceStopTarget)), .requested)
        XCTAssertEqual(ticket.observation.phase, .cancelling)
        f.clock.value = 100_012; f.controller.tick()
        XCTAssertEqual(ticket.observation.failure, .deadlineExceeded)
        f.controller.receive(.complete(failure: nil))
        try await f.exit(); f.controller.outputDidEnd()
        XCTAssertFalse(f.controller.mayHaveOwnedWork)
        XCTAssertEqual(ticket.observation.failure, .deadlineExceeded)
        XCTAssertFalse(ticket.observation.isComplete)
    }
}
