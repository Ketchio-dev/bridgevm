import Foundation
import XCTest
@testable import BridgeVMControl

/// The app's Stop asks Windows to close its apps and waits for it; only an explicit Force Stop forces.
@MainActor
final class HvfOwnedStopWaitTests: XCTestCase {
    private typealias Fixture = HvfOwnedRuntimeControllerTests.Fixture

    func testStopCommandSelection() {
        XCTAssertEqual(HvfGuestStopCommand.shutdown.line, "shutdown.exe /s /t 0", "Stop and quit: no /f")
        XCTAssertEqual(HvfGuestStopCommand.forceShutdown.line, "shutdown.exe /p /f", "Force Stop only")
    }

    func testAppStopWaitsPastTheGraceThenForceStopSendsTheForcedCommand() async throws {
        let f = try Fixture(); defer { f.clean() }
        f.controller.receive(.ready)
        f.controller.guestServiceReady()
        let ticket = try appStop(f)
        try await waitForControl(f, "shutdown.exe /s /t 0\n")
        XCTAssertEqual(f.controller.guestStopWait, .windowsClosingApps)

        f.clock.value = 281; f.controller.tick()
        XCTAssertEqual(ticket.observation.phase, .guestGrace, "The grace ending must not kill Windows")
        XCTAssertEqual(f.controller.guestStopWait, .windowsStillRunning)
        f.clock.value = 400; f.controller.tick()
        XCTAssertNil(ticket.observation.failure, "Waiting for the user is not a missed deadline")
        let target = try XCTUnwrap(f.controller.forceStopTarget)

        XCTAssertEqual(f.controller.requestForceStop(target), .requested)
        try await waitForControl(f, "shutdown.exe /s /t 0\nshutdown.exe /p /f\n")
        XCTAssertEqual(ticket.observation.phase, .cancelling)
        XCTAssertEqual(ticket.observation.deadlineUptime, 442)
        XCTAssertNil(f.controller.forceStopTarget)
        XCTAssertEqual(f.controller.guestStopWait, .turningOff)
        f.clock.value = 431; f.controller.tick() // Windows did not turn off: the runner is cancelled
        XCTAssertEqual(f.controller.guestStopWait, .turningOff)
        XCTAssertEqual(ticket.observation.phase, .cancelling)
        XCTAssertEqual(ticket.observation.deadlineUptime, 442, "Cancelling never renews the deadline")
        f.controller.receive(.complete(failure: nil))
        try await f.exit(); f.controller.outputDidEnd()
        XCTAssertTrue(ticket.observation.isComplete)
    }

    func testWindowsTurningOffAfterTheGraceCompletesTheHeldStop() async throws {
        let f = try Fixture(); defer { f.clean() }
        f.controller.receive(.ready)
        let ticket = try appStop(f)
        XCTAssertEqual(f.controller.guestStopWait, .waitingForGuestAgent)
        f.clock.value = 300; f.controller.tick()
        f.controller.receive(.complete(failure: nil))
        try await f.exit(); f.controller.outputDidEnd()
        XCTAssertTrue(ticket.observation.isComplete)
        XCTAssertNil(ticket.observation.failure)
        XCTAssertFalse(f.controller.mayHaveOwnedWork)
    }

    func testALateForceStopStillReachesTheCLIAsAValidObservation() async throws {
        let f = try Fixture(); defer { f.clean() }
        f.controller.receive(.ready)
        f.controller.guestServiceReady()
        let ticket = try appStop(f)
        try await waitForControl(f, "shutdown.exe /s /t 0\n")
        f.clock.value = 600; f.controller.tick() // a CLI stop joins this ticket (NativeRuntimeStopLedger)
        XCTAssertEqual(f.controller.requestForceStop(try XCTUnwrap(f.controller.forceStopTarget)), .requested)
        XCTAssertEqual(ticket.observation.deadlineUptime, 642)
    }

    func testStopAtTheLoginScreenPressesThePowerButtonThenWaitsForWindowsWithTheSameGrace() async throws {
        let f = try Fixture(); defer { f.clean() }
        f.controller.receive(.ready) // no SERVICE start: no agent
        var presses = 0
        let ticket = try appStop(f, pressPowerButton: { presses += 1; return true })
        XCTAssertEqual(presses, 1)
        XCTAssertEqual(f.controller.guestStopWait, .windowsClosingApps)
        XCTAssertTrue(try Data(contentsOf: URL(fileURLWithPath: f.base.config.ctlFilePath)).isEmpty,
                      "Without the agent nothing is written to the agent channel")
        guard case .existing = f.controller.requestStop(target: f.controller.identity, operationID: UUID(),
            pressPowerButton: { presses += 1; return true }) else {
            return XCTFail("A second Stop joins the first")
        }
        XCTAssertEqual(presses, 1, "One press per Stop")

        f.clock.value = 281; f.controller.tick()
        XCTAssertEqual(ticket.observation.phase, .guestGrace, "The grace ending must not kill Windows")
        XCTAssertEqual(f.controller.guestStopWait, .windowsStillRunning)
        XCTAssertNotNil(f.controller.forceStopTarget, "Force Stop stays offered")
        XCTAssertNil(ticket.observation.failure)

        // Windows honours the button and turns off: the held Stop completes.
        f.controller.receive(.complete(failure: nil))
        try await f.exit(); f.controller.outputDidEnd()
        XCTAssertTrue(ticket.observation.isComplete)
        XCTAssertNil(ticket.observation.failure)
    }

    /// A locked Windows refuses the request: a `bridgevm app stop` that is still waiting asks again after the sign-in.
    func testAStopRefusedByALockedWindowsAsksAgainSoon() async throws {
        let f = try Fixture(); defer { f.clean() }
        let session = bind(f)
        f.controller.receive(.ready)
        f.controller.guestServiceReady()
        XCTAssertEqual(session.stopOwned(expectedToken: f.controller.identity.token), .requested)
        session.handle(.commandOutput(label: "shutdown.exe /s /t 0", body: "The machine is locked and cannot be shut down without the force option.(1271)"))
        session.continueStop(force: false)
        try await waitForControl(f, "shutdown.exe /s /t 0\n")
        f.clock.value += 10; f.controller.tick()
        XCTAssertEqual(session.ownedController?.guestStopWait, .windowsStillRunning)
        session.continueStop(force: false)
        try await waitForControl(f, "shutdown.exe /s /t 0\nshutdown.exe /s /t 0\n")
    }

    /// Windows cancelled its shutdown (an app held it and the user chose Cancel): past the grace, the Stop
    /// can ask again instead of leaving only Force Stop.
    func testPastTheGraceTheStopAsksWindowsAgain() async throws {
        let f = try Fixture(); defer { f.clean() }
        f.controller.receive(.ready)
        f.controller.guestServiceReady()
        let ticket = try appStop(f)
        try await waitForControl(f, "shutdown.exe /s /t 0\n")
        XCTAssertFalse(f.controller.askGuestAgain(pressPowerButton: nil), "not before the grace ends")
        f.clock.value = 281; f.controller.tick()
        XCTAssertEqual(f.controller.guestStopWait, .windowsStillRunning)
        XCTAssertTrue(f.controller.askGuestAgain(pressPowerButton: nil))
        try await waitForControl(f, "shutdown.exe /s /t 0\nshutdown.exe /s /t 0\n")
        XCTAssertEqual(f.controller.guestStopWait, .windowsClosingApps, "the grace starts over")
        f.clock.value = 462; f.controller.tick()
        XCTAssertEqual(f.controller.guestStopWait, .windowsStillRunning)
        XCTAssertEqual(ticket.observation.phase, .guestGrace)
        XCTAssertNil(ticket.observation.failure)
        f.controller.receive(.complete(failure: nil))
        try await f.exit(); f.controller.outputDidEnd()
        XCTAssertTrue(ticket.observation.isComplete)
    }

    /// Quit while an earlier Shut Down outlasted its grace (Windows cancelled it, the user kept working):
    /// "Shut Down and Quit" asks Windows again, as its dialog says, instead of only offering Force Stop.
    func testQuitAfterWindowsCancelledAnEarlierStopAsksWindowsAgain() async throws {
        let f = try Fixture(); defer { f.clean() }
        let session = bind(f)
        f.controller.receive(.ready)
        f.controller.guestServiceReady()
        XCTAssertEqual(session.stopOwned(expectedToken: f.controller.identity.token), .requested)
        try await waitForControl(f, "shutdown.exe /s /t 0\n")
        session.requestTerminationStop()
        try await waitForControl(f, "shutdown.exe /s /t 0\n") // within the grace Windows is still shutting down
        f.clock.value = 281; f.controller.tick()
        XCTAssertEqual(session.stopWait, .windowsStillRunning)
        session.requestTerminationStop()
        try await waitForControl(f, "shutdown.exe /s /t 0\nshutdown.exe /s /t 0\n")
        XCTAssertEqual(session.stopWait, .windowsClosingApps)
        session.requestTerminationStop() // the quit's next poll: the grace started over
        try await waitForControl(f, "shutdown.exe /s /t 0\nshutdown.exe /s /t 0\n")
    }

    func testForceStopAfterThePowerButtonCancelsTheHeldStopAtOnce() throws {
        let f = try Fixture(); defer { f.clean() }
        f.controller.receive(.ready)
        let ticket = try appStop(f, pressPowerButton: { true })
        f.clock.value = 500; f.controller.tick()
        XCTAssertEqual(f.controller.requestForceStop(try XCTUnwrap(f.controller.forceStopTarget)), .requested)
        XCTAssertEqual(ticket.observation.phase, .cancelling)
        XCTAssertEqual(ticket.observation.deadlineUptime, 512)
    }

    func testStopWithTheAgentReadyKeepsTheAgentPathAndDoesNotPress() async throws {
        let f = try Fixture(); defer { f.clean() }
        f.controller.receive(.ready)
        f.controller.guestServiceReady()
        var presses = 0
        _ = try appStop(f, pressPowerButton: { presses += 1; return true })
        try await waitForControl(f, "shutdown.exe /s /t 0\n")
        XCTAssertEqual(presses, 0)
    }

    func testAnUndeliveredPressWaitsForTheAgentAsBefore() async throws {
        let f = try Fixture(); defer { f.clean() }
        f.controller.receive(.ready)
        _ = try appStop(f, pressPowerButton: { false })
        XCTAssertEqual(f.controller.guestStopWait, .waitingForGuestAgent)
        f.controller.guestServiceReady()
        try await waitForControl(f, "shutdown.exe /s /t 0\n")
    }

    func testTheSessionStopWritesPOWERBUTTONToTheInputChannelWithoutTheAgent() throws {
        let f = try Fixture(); defer { f.clean() }
        let evidence = URL(fileURLWithPath: f.base.config.evidenceDir)
        try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
        let session = bind(f)
        f.controller.receive(.ready)

        XCTAssertEqual(session.stopOwned(expectedToken: f.controller.identity.token), .requested)
        XCTAssertEqual(try String(contentsOf: evidence.appendingPathComponent("input.ctl"), encoding: .utf8),
                       "POWERBUTTON\n")
        XCTAssertEqual(session.stopWait, .windowsClosingApps)
        XCTAssertNotNil(session.forceStopTarget)
    }

    /// Signing out of Windows ends the guest agent (its task runs with the user's token, bvagent-task.ps1),
    /// so the Stop's request to the agent never runs: the Stop presses the power button too, and so
    /// does Shut Down Again.
    func testAStopAfterTheAgentWentSilentPressesThePowerButton() async throws {
        let f = try Fixture(); defer { f.clean() }
        let evidence = URL(fileURLWithPath: f.base.config.evidenceDir)
        try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
        let log = evidence.appendingPathComponent("run.log"), input = evidence.appendingPathComponent("input.ctl")
        let presses = { ((try? String(contentsOf: input, encoding: .utf8)) ?? "").components(separatedBy: "POWERBUTTON\n").count - 1 }
        try "BVAGENT READY host=test t=1\nBVAGENT SERVICE start t=2\n".write(to: log, atomically: true, encoding: .utf8)
        let session = bind(f)
        session.poll()
        f.controller.receive(.ready)
        // The user signed out: the probe's keepalive goes unanswered.
        try append("BVAGENT SERVICE overdue clip-poll awaiting-reply=true t=40000\n", to: log)
        session.poll()

        XCTAssertEqual(session.stopOwned(expectedToken: f.controller.identity.token), .requested)
        try await waitForControl(f, "shutdown.exe /s /t 0\n")
        session.poll(); session.poll()
        XCTAssertEqual(presses(), 1, "The agent is silent: the power button is pressed once")
        XCTAssertEqual(session.stopWait, .windowsClosingApps)

        f.clock.value = 281; session.poll()
        XCTAssertEqual(session.stopWait, .windowsStillRunning)
        XCTAssertTrue(session.askWindowsToShutDownAgain())
        XCTAssertEqual(presses(), 2, "Shut Down Again presses it again")
        try await waitForControl(f, "shutdown.exe /s /t 0\nshutdown.exe /s /t 0\n")
    }

    func testForceStopWithoutTheAgentCancelsTheHeldStopAtOnce() throws {
        let f = try Fixture(); defer { f.clean() }
        f.controller.receive(.ready)
        let ticket = try appStop(f)
        f.clock.value = 500; f.controller.tick()
        let target = try XCTUnwrap(f.controller.forceStopTarget)
        XCTAssertEqual(f.controller.requestForceStop(target), .requested)
        XCTAssertEqual(ticket.observation.phase, .cancelling)
        XCTAssertEqual(ticket.observation.deadlineUptime, 512)
        XCTAssertNil(ticket.observation.failure)
        XCTAssertTrue(try Data(contentsOf: URL(fileURLWithPath: f.base.config.ctlFilePath)).isEmpty)
    }

    func testTheSessionStopHoldsAndPublishesWhatWindowsIsDoing() throws {
        let f = try Fixture(); defer { f.clean() }
        let session = bind(f)
        let token = f.controller.identity.token
        f.controller.receive(.ready)

        XCTAssertEqual(session.stopOwned(expectedToken: token), .requested)
        XCTAssertEqual(session.stopWait, .waitingForGuestAgent)
        XCTAssertEqual(session.stopWait?.message,
                       "Waiting for Guest Tools to accept the shutdown request. To stop waiting, use Force Stop.")
        f.clock.value = 290; f.controller.tick()
        XCTAssertEqual(f.controller.operation?.observation.phase, .guestGrace)
        XCTAssertEqual(session.stopWait, .windowsStillRunning)
        XCTAssertNotNil(session.forceStopTarget)
        XCTAssertTrue(session.blocksAppTermination)
    }

    func testGuestInputKeepsWorkingWhileTheStopWaitsForWindows() throws {
        let f = try Fixture(); defer { f.clean() }
        let evidence = URL(fileURLWithPath: f.base.config.evidenceDir)
        try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
        let log = evidence.appendingPathComponent("run.log")
        try "BVAGENT READY host=test t=1\nBVAGENT SERVICE start t=2\n".write(to: log, atomically: true, encoding: .utf8)
        let session = bind(f)
        // Synthetic owned-boot boundary and capability reply, not a real Windows receipt.
        session.beginOwnedInputBoot()
        session.poll(); session.poll() // the READY batch resets the stream; the next poll asks for capabilities
        let request = try XCTUnwrap(try commands(f).last)
        let id = request.split(separator: " ").last ?? "missing"
        try append("BVAGENT CMD \(request) exit=0\nBVINPUT_CAPS \(id) 3 TEXTINPUT KEYINPUT POINTERINPUT 65536\n"
            + "BVAGENT END \(request)\n", to: log)
        session.poll(); session.poll()
        f.controller.receive(.ready)

        XCTAssertEqual(session.stopOwned(expectedToken: f.controller.identity.token), .requested)
        session.poll()
        XCTAssertTrue(session.sendKey("enter"), "Windows still runs: the user may have to save or answer it")
        XCTAssertEqual(try commands(f).filter { $0.hasPrefix("KEYINPUT ") }.count, 1)
        f.clock.value = 290; f.controller.tick(); session.poll()
        XCTAssertEqual(f.controller.guestStopWait, .windowsStillRunning)
        XCTAssertTrue(session.sendKey("enter"), "The held Stop keeps input after its grace")

        let target = try XCTUnwrap(session.forceStopTarget)
        XCTAssertEqual(session.requestForceStop(target), .requested)
        session.poll()
        XCTAssertFalse(session.sendKey("enter"), "Force Stop closes Windows' apps without asking")
    }

    /// Text other than printable ASCII still reaches Windows while the Stop waits for it (a file name in a Save
    /// dialog): the Mac's Korean or Japanese input source stays usable, the text goes on the ordered route, and where
    /// input.ctl takes input it goes as a clipboard paste.
    func testNonASCIITextReachesWindowsWhileTheStopWaitsForIt() throws {
        let f = try Fixture(); defer { f.clean() }
        let evidence = URL(fileURLWithPath: f.base.config.evidenceDir)
        try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
        let log = evidence.appendingPathComponent("run.log")
        try "BVAGENT READY host=test t=1\nBVAGENT SERVICE start t=2\n".write(to: log, atomically: true, encoding: .utf8)
        let session = bind(f)
        session.beginOwnedInputBoot()
        session.poll(); session.poll()
        let request = try XCTUnwrap(try commands(f).last)
        let id = request.split(separator: " ").last ?? "missing"
        try append("BVAGENT CMD \(request) exit=0\nBVINPUT_CAPS \(id) 3 TEXTINPUT KEYINPUT POINTERINPUT 65536\n"
            + "BVAGENT END \(request)\n", to: log)
        session.poll(); session.poll()
        f.controller.receive(.ready)
        XCTAssertEqual(session.stopOwned(expectedToken: f.controller.identity.token), .requested)
        session.poll()

        XCTAssertTrue(session.guestTakesNonASCIIText, "no Roman-only input sources")
        XCTAssertEqual(session.sendText("\u{E9}"), .acceptedForProcessing)
        let text = try XCTUnwrap(try commands(f).last)
        XCTAssertTrue(text.hasPrefix("TEXTINPUT "))
        let textID = try XCTUnwrap(text.split(separator: " ").dropFirst().first)
        // The agent didn't advertise QUEUED_DISPATCH: a multiline draft falls back to a clipboard paste.
        var draft = "첫 줄\n둘째 줄"
        var sent = 0
        XCTAssertEqual(HvfKeyboardDraft.submit(&draft, to: session) { sent += 1 }, .acceptedForProcessing)
        XCTAssertTrue(session.sendKey("tab"))
        let label = "TEXTINPUT \(textID)"
        try append("BVAGENT CMD \(label) exit=0\nBVINPUT_INSERTED \(textID) 2\nBVAGENT END \(label)\n", to: log)
        session.poll()
        let marker = try XCTUnwrap(session.legacyPaste.pending?.marker)
        let receipt = "BVAGENT CMD \(marker) exit=0\n\(marker)\nBVAGENT END \(marker)\n"
        try append(receipt + receipt, to: log)
        session.poll()
        XCTAssertEqual(sent, 1)
        let input = try String(contentsOf: evidence.appendingPathComponent("input.ctl"), encoding: .utf8)
        XCTAssertTrue(input.hasSuffix("KEY ctrl+v\nKEY tab\n"), input)
    }

    /// The window stays open while Windows shows "apps are preventing shutdown": resizing it still resizes
    /// Windows, and its pointer stays the guest's.
    func testTheDisplayKeepsWorkingWhileTheStopWaitsForWindows() throws {
        let f = try Fixture(); defer { f.clean() }
        let evidence = URL(fileURLWithPath: f.base.config.evidenceDir)
        try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
        let session = bind(f)
        session.beginOwnedInputBoot() // binds this run's input channel, as an owned boot does
        f.controller.receive(.ready)
        XCTAssertEqual(session.stopOwned(expectedToken: f.controller.identity.token), .requested)
        XCTAssertEqual(session.connectionState, .stopping)
        XCTAssertTrue(session.guestCursorIsLive)

        session.displayViewResized(to: CGSize(width: 1600, height: 900), settled: true)
        let input = { (try? String(contentsOf: evidence.appendingPathComponent("input.ctl"), encoding: .utf8)) ?? "" }
        XCTAssertTrue(input().contains("RESIZE 1600x900"), input())

        let target = try XCTUnwrap(session.forceStopTarget)
        XCTAssertEqual(session.requestForceStop(target), .requested)
        session.poll()
        XCTAssertEqual(session.stopWait, .turningOff, "The library and the VM window say so until the VM is off")
        XCTAssertFalse(session.guestCursorIsLive, "Force Stop ends the wait")
        session.displayViewResized(to: CGSize(width: 1280, height: 800), settled: true)
        XCTAssertFalse(input().contains("RESIZE 1280x800"), "Windows is being forced off: nothing more is sent")
    }

    func testAStopNeverOpensANewInputNegotiation() throws {
        let f = try Fixture(); defer { f.clean() }
        let evidence = URL(fileURLWithPath: f.base.config.evidenceDir)
        try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
        try "BVAGENT READY host=test t=1\nBVAGENT SERVICE start t=2\n".write(
            to: evidence.appendingPathComponent("run.log"), atomically: true, encoding: .utf8)
        let session = bind(f)
        session.beginOwnedInputBoot()
        session.poll() // the READY batch: the stream has not asked for capabilities yet
        f.controller.receive(.ready)

        XCTAssertEqual(session.stopOwned(expectedToken: f.controller.identity.token), .requested)
        session.poll(); session.poll()
        XCTAssertEqual(try commands(f).filter { $0.hasPrefix("INPUTCAPS") }, [],
                       "The Stop may have found the control file replaced: it writes nothing new there")
        XCTAssertTrue(session.sendKey("enter"), "Input goes through the legacy device path")
    }

    private func bind(_ f: Fixture) -> HvfEngineSession {
        let session = HvfEngineSession(config: f.base.config, repoRoot: f.base.root,
            processIsRunning: { _ in false }, vtpmKeyProvider: f.base.keys)
        session.process = f.process
        session.ownedProcessIdentity = f.controller.identity
        session.ownedController = f.controller
        let token = f.controller.identity.token
        f.controller.onChange = { [weak session] in session?.ownedRuntimeChanged(token: token) }
        return session
    }

    private func commands(_ f: Fixture) throws -> [String] {
        try String(contentsOfFile: f.base.config.ctlFilePath, encoding: .utf8).split(separator: "\n").map(String.init)
    }

    private func append(_ value: String, to log: URL) throws {
        let handle = try FileHandle(forWritingTo: log)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(value.utf8))
    }

    private func appStop(_ f: Fixture, pressPowerButton: (@MainActor () -> Bool)? = nil) throws -> HvfOwnedStopOperation {
        guard case let .accepted(ticket) = f.controller.requestStop(
            target: f.controller.identity, operationID: UUID(),
            pressPowerButton: pressPowerButton) else {
            throw CocoaError(.executableRuntimeMismatch)
        }
        return ticket
    }

    private func waitForControl(_ f: Fixture, _ expected: String) async throws {
        let path = f.base.config.ctlFilePath
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while (try? String(contentsOfFile: path, encoding: .utf8)) != expected,
              ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), expected)
        try await Task.sleep(nanoseconds: 20_000_000) // the delivery callback hops back to the main actor
    }
}
