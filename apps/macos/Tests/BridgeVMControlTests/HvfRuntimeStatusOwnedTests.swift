import Darwin
import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfRuntimeStatusOwnedTests: XCTestCase {
    func testOwnedObservationReadsRetainedConnectionWithoutConsumingLogs() throws {
        let f = try HvfRuntimeStatusOwnedFixture()
        defer { f.clean() }
        let identity = f.start()
        let log = URL(fileURLWithPath: f.owned.config.evidenceDir).appendingPathComponent("run.log")
        let unread = Data("BVAGENT READY host=never-read-by-status t=1\n".utf8)
        try unread.write(to: log)
        let effects = f.effects, events = f.session.events, heartbeat = f.session.lastHeartbeatAge
        for (state, name) in [(HvfConnectionState.booting, "booting"), (.connected(host: "private-fixture-host"), "connected"),
                              (.stopping, "stopping"), (.timedOut, "timedOut"), (.stopped, "stopped")] {
            f.session.connectionState = state
            let value = try f.status()
            XCTAssertEqual(value.ownership, .owned)
            XCTAssertEqual(value.connectionState, name)
            XCTAssertEqual(value.ownedProcess?.token, identity.token.uuidString)
            XCTAssertEqual(value.ownedProcess?.processID, identity.processID)
            XCTAssertNil(value.lastOwnedExit); XCTAssertEqual(value.graphicsMode, .basic3DOff)
            XCTAssertFalse(String(decoding: try NativeRuntimeSocket.encode(value), as: UTF8.self).contains("private-fixture-host"))
        }
        XCTAssertEqual(f.effects, effects)
        XCTAssertEqual(f.session.events, events)
        XCTAssertEqual(f.session.lastHeartbeatAge, heartbeat)
        XCTAssertEqual(try Data(contentsOf: log), unread)
        f.session.connectionState = .booting
        try f.exitChild()
        f.session.poll()
        XCTAssertEqual(f.session.lastOwnedExit?.status, 7)
    }

    func testStatusDistinguishesAnAgentHelloFromTheCurrentBootsCommandService() async throws {
        let f = try HvfRuntimeStatusOwnedFixture()
        defer { f.clean() }
        f.start()
        func check(_ state: String, _ started: Bool) throws {
            let value = try f.status()
            XCTAssertEqual(value.connectionState, state)
            let data = try NativeRuntimeSocket.encode(value)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(json["guestServiceStarted"] as? Bool, started)
        }
        f.session.handle(.ready(host: "WIN", tMs: 1))
        try check("connected", false)
        f.session.handle(.serviceStart(tMs: 3))
        try check("connected", true)
        f.session.handle(.unknown(HvfGuestResetRecord.processRecreation))
        try check("booting", false)
        f.session.handle(.serviceStart(tMs: 4))
        try check("connected", true)
        try f.exitChild()
        f.session.poll()
        XCTAssertEqual(f.session.connectionState, .stopped)
    }

    func testStatusReportsTheLatestWindowsToolsIDWithoutAssumingServiceReadiness() async throws {
        let f = try HvfRuntimeStatusOwnedFixture()
        defer { f.clean() }
        let root = f.library.rootURL, id = f.config.slug
        XCTAssertTrue(VMLibrary.save(f.config, rootURL: root))
        let owner = try NativeRuntimeControlTestSupport.owner(f.library)
        defer { owner.close() }
        f.start()
        f.run.controller.receive(.ready)
        f.run.controller.receive(.helperStarted(pid: 1235, generation: 0))
        func check(_ expected: String?) async throws {
            let status = await Task.detached { NativeCLIRuntimeStatus.snapshot(rootURL: root, id: id) }.value
            let data = try JSONEncoder().encode(status)
            let report = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let session = try XCTUnwrap((report["sessions"] as? [[String: Any]])?.first)
            XCTAssertEqual(session["lastReportedGuestToolsID"] as? String, expected)
            XCTAssertEqual(status.text.contains("Last reported Guest Tools ID:"), expected != nil)
            XCTAssertFalse(status.text.contains("private"))
        }
        f.session.handle(.ready(host: "WIN agent=0123456789abcdef", tMs: 1))
        try await check("0123456789abcdef")
        XCTAssertEqual(try f.status().guestServiceStarted, false)
        f.session.handle(.ready(host: "WIN agent=private", tMs: 2))
        try await check(nil)
        f.session.handle(.ready(host: "WIN agent=fedcba9876543210", tMs: 3))
        try await check("fedcba9876543210")
        f.session.handle(.unknown(HvfGuestResetRecord.processRecreation))
        try await check(nil)
        try f.exitChild()
        f.session.poll()
    }

    func testLinuxSleepTakesPrecedenceOverAnEarlierAgentReplyUntilWake() throws {
        let f = try HvfRuntimeStatusOwnedFixture()
        defer { f.clean() }
        f.session.config.linuxGuest = true
        f.start()
        f.run.controller.receive(.ready)
        f.run.controller.receive(.helperStarted(pid: 1235, generation: 0))
        f.session.handle(.unknown("BVQGA ready"))
        XCTAssertEqual(try f.status().guestServiceStarted, true)
        f.session.handle(.unknown("BVSLEEP asleep"))
        let sleeping = try f.status()
        XCTAssertEqual(sleeping.guestServiceStarted, false)
        XCTAssertTrue(sleeping.cliLines.joined().contains("Linux is asleep"))
        let data = try NativeRuntimeSocket.encode(sleeping)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["guestAsleep"] as? Bool, true)
        f.session.handle(.unknown("BVPAUSE paused"))
        XCTAssertEqual(try f.status().cliLines.first, "State: Paused")
        f.session.handle(.unknown("BVPAUSE resumed ms=10"))
        XCTAssertEqual(try f.status().guestServiceStarted, false)
        f.session.handle(.unknown("BVSLEEP awake"))
        XCTAssertFalse(try f.status().cliLines.joined().contains("asleep"))
        XCTAssertEqual(try f.status().guestServiceStarted, true)
        try f.exitChild()
        f.session.poll()
    }

    func testUnmountedDiskOverridesTheLastGuestHelloUntilExit() throws {
        let f = try HvfRuntimeStatusOwnedFixture()
        defer { f.clean() }
        f.start()
        f.session.handle(.serviceStart(tMs: 1))
        XCTAssertEqual(try f.status().guestServiceStarted, true)
        f.session.volumeUnmounted(URL(fileURLWithPath: f.session.config.targetDiskPath).deletingLastPathComponent())
        XCTAssertTrue(f.session.driveDisconnected)
        let status = try f.status()
        XCTAssertEqual(status.guestServiceStarted, false)
        XCTAssertEqual(status.driveDisconnected, true)
        XCTAssertTrue(status.cliLines.first?.contains("disconnected") == true, "\(status.cliLines)")
        try f.exitChild()
        f.session.poll()
        XCTAssertEqual(try f.status().cliLines.first, "State: Stopped")
    }

    func testPauseAndResumeReachCLIStatusWithoutChangingTheConnection() async throws {
        let f = try HvfRuntimeStatusOwnedFixture()
        defer { f.clean() }
        let root = f.library.rootURL, id = f.config.slug
        XCTAssertTrue(VMLibrary.save(f.config, rootURL: root))
        let owner = try NativeRuntimeControlTestSupport.owner(f.library)
        defer { owner.close() }
        f.start()
        XCTAssertEqual(f.session.requestPause(), .requested)
        XCTAssertEqual(try f.status().cliLines.first, "State: Paused", "Input is held while pausing")
        let log = f.session.config.runLogURL
        try Data("BVAGENT READY host=test t=1\nBVPAUSE paused\n".utf8).write(to: log)
        f.session.poll()
        XCTAssertEqual(f.session.pause, .paused)
        func checkStatus(_ state: String, paused: Bool) async throws {
            let status = await Task.detached { NativeCLIRuntimeStatus.snapshot(rootURL: root, id: id) }.value
            XCTAssertTrue(status.text.contains("State: \(state)\n"), status.text)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(status)) as? [String: Any])
            XCTAssertEqual(json["schema"] as? String, "bridgevm.app-runtime.v1")
            let session = try XCTUnwrap((json["sessions"] as? [[String: Any]])?.first)
            XCTAssertEqual(session["connectionState"] as? String, "connected")
            XCTAssertEqual(session["suspending"] as? Bool, state == "Suspending" ? true : nil)
            if paused { XCTAssertEqual(session["paused"] as? Bool, true) }
            else { XCTAssertNil(session["paused"]) }
        }
        try await checkStatus("Paused", paused: true)

        XCTAssertEqual(f.session.requestResume(), .requested)
        XCTAssertEqual(try f.status().cliLines.first, "State: Paused", "Input is held until the resume record")
        let file = try FileHandle(forWritingTo: log)
        try file.seekToEnd()
        try file.write(contentsOf: Data("BVPAUSE resumed paused_ms=200 vtimer_offset=0x2b\n".utf8))
        try file.close()
        f.session.poll()
        XCTAssertEqual(f.session.pause, .running)
        try await checkStatus("Running", paused: false)
        f.session.handle(.unknown("BVSUSPEND saving"))
        try await checkStatus("Suspending", paused: true)
        f.session.suspendReported("BVSUSPEND failed: No space left")
        try await checkStatus("Running", paused: false)
        try f.exitChild()
        f.session.poll()
        XCTAssertEqual(f.session.connectionState, .stopped)
    }

    func testCLIRestartTargetsOneBootAndCannotOfferOrSendReset() async throws {
        let f = try HvfRuntimeStatusOwnedFixture()
        defer { f.clean() }
        let root = f.library.rootURL, id = f.config.slug
        XCTAssertTrue(VMLibrary.save(f.config, rootURL: root))
        let owner = try NativeRuntimeControlTestSupport.owner(f.library)
        defer { owner.close() }
        let run = f.start()
        f.run.controller.receive(.ready)
        f.run.controller.receive(.helperStarted(pid: 1235, generation: 0))
        let log = f.session.config.runLogURL
        try Data("BVAGENT READY host=test t=1\n".utf8).write(to: log)
        f.session.poll()
        let boot = try XCTUnwrap(f.status().guestBoot)
        func restart() async -> NativeCLIRuntimeRestart {
            await Task.detached { NativeCLIRuntimeRestart.run(rootURL: root, id: id) }.value
        }
        let noAgent = await restart()
        XCTAssertEqual(noAgent.requested, false)
        XCTAssertTrue(noAgent.text.contains("Guest Tools"), noAgent.text)
        XCTAssertNil(f.session.resetConfirmation)
        f.session.serviceStarted = true
        f.session.handle(.unknown("BVPAUSE paused"))
        let paused = await restart()
        XCTAssertEqual(paused.requested, false)
        XCTAssertEqual(f.session.pause, .paused)
        f.session.handle(.unknown("BVPAUSE resumed ms=12"))
        let accepted = await restart()
        XCTAssertEqual(accepted.requested, true, accepted.text)
        XCTAssertEqual(accepted.guestBoot, boot)
        XCTAssertEqual(accepted.target?.runToken, run.token.uuidString)
        let duplicate = await restart()
        XCTAssertEqual(duplicate.requested, false)
        XCTAssertNil(f.session.resetConfirmation)
        f.session.guestBootChanged()
        f.session.serviceStarted = true
        let handlers = NativeRuntimeAppHandlers(appInstanceID: "app", validateOwner: {}, library: { f.library })
        let reply = try handlers.answer(.restart(vmID: id, run: .init(run), boot: boot), expires: .infinity)
        XCTAssertNotNil((reply as? NativeRuntimeReply<Bool>)?.reason)
        XCTAssertNil(f.session.restartRequest)
        let commands = try String(contentsOfFile: f.session.config.ctlFilePath, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(commands.filter { $0 == HvfEngineSession.guestRestartCommand }.count, 1)
        let lines = try String(contentsOf: log.deletingLastPathComponent().appendingPathComponent("input.ctl"), encoding: .utf8)
        XCTAssertFalse(lines.contains("RESET") || lines.contains("RESUME"))
        try f.exitChild()
        f.session.poll()
    }

    func testPauseControlCannotWriteToAStaleRunOrResumeAStoppingVM() throws {
        let f = try HvfRuntimeStatusOwnedFixture()
        defer { f.clean() }
        let identity = f.start()
        f.run.controller.receive(.ready)
        f.run.controller.receive(.helperStarted(pid: 1235, generation: 0))
        let input = f.session.config.runLogURL.deletingLastPathComponent().appendingPathComponent("input.ctl")
        let initial = try? Data(contentsOf: input)
        var currentOwner = true
        let handlers = NativeRuntimeAppHandlers(appInstanceID: "app", validateOwner: {
            if !currentOwner { throw NativeRuntimeError.ownerUnavailable }
        }, library: { f.library })
        func refused(_ change: NativeRuntimeCall.Pause, run: NativeRuntimeProcessObservation? = nil,
                     expires: Double = .infinity) throws -> Bool {
            let reply = try handlers.answer(.pause(vmID: f.config.slug, run: run ?? .init(identity), change), expires: expires)
            return (reply as? NativeRuntimeReply<Bool>)?.reason != nil
        }
        XCTAssertTrue(try refused(.pause, run: .init(token: UUID().uuidString, processID: identity.processID)))
        XCTAssertTrue(try refused(.pause, run: .init(token: identity.token.uuidString, processID: identity.processID + 1)))
        XCTAssertThrowsError(try refused(.pause, expires: 0))
        currentOwner = false
        XCTAssertThrowsError(try refused(.pause))
        currentOwner = true
        f.session.handle(.unknown("BVPAUSE paused"))
        let lock = try FileHandle(forWritingTo: input)
        XCTAssertEqual(flock(lock.fileDescriptor, LOCK_EX | LOCK_NB), 0)
        // A stuck reader must not stall the main actor and let an expired command run later.
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { try? lock.close() }
        XCTAssertTrue(try refused(.resume))
        try lock.close()
        f.session.connectionState = .stopping
        XCTAssertTrue(try refused(.resume))
        f.session.connectionState = .booting
        try f.exitChild(confirmed: false) // Process exited but the owning timer has not polled yet.
        XCTAssertTrue(try refused(.resume))
        XCTAssertEqual(try? Data(contentsOf: input), initial)
        f.session.poll()
    }

    func testPauseDoesNotOverrideStartupShutdownOrFailure() throws {
        let f = try HvfRuntimeStatusOwnedFixture()
        defer { f.clean() }
        f.session.handle(.unknown("BVPAUSE paused"))
        XCTAssertNil(try f.status().paused, "No retained process")
        f.owned.existingRuntime = true
        XCTAssertTrue(f.session.attachToRunningVM())
        f.session.handle(.unknown("BVPAUSE paused"))
        let start = HvfGUIStartOperation(configuration: f.session.config)
        func checkPrecedence(_ state: String) throws {
            var value = try f.status()
            XCTAssertNil(value.paused)
            value.paused = true // Even an overlapping wire observation must not hide this state.
            XCTAssertEqual(value.cliLines.first, "State: \(state)")
        }
        f.session.guiStartOperation = start
        try checkPrecedence("Preparing to start")
        start.finish(.observedAttachment)
        f.session.connectionState = .stopping
        try checkPrecedence("Shutting down")
        f.session.connectionState = .timedOut
        try checkPrecedence("Needs attention. Check the VM in BridgeVM.")
        f.session.connectionState = .booting
        f.session.handle(.diskFinalSaveFailed)
        XCTAssertNil(try f.status().paused, "A dashboard failure takes precedence")
    }

    func testExitedChildRemainsOwnedUntilSessionExplicitlyObservesItsExit() throws {
        let f = try HvfRuntimeStatusOwnedFixture()
        defer { f.clean() }
        let identity = f.start()
        try f.exitChild()
        let effects = f.effects, before = f.session.runtimeObservation()
        let unpolled = try f.status()
        XCTAssertEqual(unpolled.ownership, .owned, "Status must not refresh liveness by polling the Process")
        XCTAssertNil(unpolled.lastOwnedExit)
        XCTAssertEqual(f.session.runtimeObservation(), before)
        XCTAssertEqual(f.effects, effects)
        f.session.poll() // The existing runtime lifecycle, never the status query, observes the exit.
        let terminal = try f.status()
        XCTAssertEqual(terminal.ownership, .ownedExitObserved)
        XCTAssertEqual(terminal.connectionState, "stopped")
        XCTAssertNil(terminal.ownedProcess)
        XCTAssertEqual(terminal.lastOwnedExit?.process.token, identity.token.uuidString)
        XCTAssertEqual(terminal.lastOwnedExit?.process.processID, identity.processID)
        XCTAssertEqual(terminal.lastOwnedExit?.reason, "exit")
        XCTAssertEqual(terminal.lastOwnedExit?.status, 7); XCTAssertNil(terminal.graphicsMode)
        XCTAssertEqual(f.effects, effects)
    }

    func testAttachedObservationDoesNotClaimOwnershipOrProbeAgain() throws {
        let f = try HvfRuntimeStatusOwnedFixture()
        defer { f.clean() }
        f.owned.existingRuntime = true
        XCTAssertTrue(f.session.attachToRunningVM())
        let effects = f.effects, before = f.session.runtimeObservation()
        let value = try f.status()
        XCTAssertEqual(value.ownership, .attachedObservation)
        XCTAssertEqual(value.connectionState, "booting")
        XCTAssertNil(value.ownedProcess)
        XCTAssertNil(value.lastOwnedExit); XCTAssertEqual(value.graphicsMode, .unverified)
        XCTAssertEqual(f.effects, effects)
        XCTAssertEqual(f.session.runtimeObservation(), before)
        XCTAssertEqual(f.owned.launches, 0)
        XCTAssertEqual(f.owned.keys.requests, 0)
    }

    func testAttachedObservationKeepsPriorOwnedExitAsHistoryOnly() throws {
        let f = try HvfRuntimeStatusOwnedFixture()
        defer { f.clean() }
        let identity = f.start()
        try f.exitChild()
        f.session.poll()
        f.session.handle(.unknown("BVPAUSE paused")) // A stale record cannot pause an exited run.
        let exited = try f.status()
        XCTAssertEqual(exited.ownership, .ownedExitObserved)
        XCTAssertNil(exited.paused)
        XCTAssertEqual(exited.lastOwnedExit?.reason, "exit")
        XCTAssertEqual(exited.lastOwnedExit?.status, 7)
        f.owned.existingRuntime = true
        XCTAssertTrue(f.session.attachToRunningVM())
        f.session.handle(.unknown("BVPAUSE paused"))
        let effects = f.effects
        let attached = try f.status()
        XCTAssertEqual(attached.connectionState, "booting")
        XCTAssertEqual(attached.cliLines.first, "State: Paused")
        XCTAssertEqual(attached.ownership, .attachedObservation)
        XCTAssertNil(attached.ownedProcess)
        XCTAssertEqual(attached.lastOwnedExit, exited.lastOwnedExit)
        XCTAssertEqual(attached.lastOwnedExit?.process.token, identity.token.uuidString); XCTAssertEqual(attached.graphicsMode, .unverified)
        XCTAssertEqual(f.effects, effects)
    }
}

@MainActor
private final class HvfRuntimeStatusOwnedFixture {
    let run: HvfOwnedRuntimeControllerTests.Fixture
    var owned: HvfOwnedRuntimeFixture { run.base }
    let config: VMConfig
    let session: HvfEngineSession
    let library: LibraryModel
    var effects: [Int] { [owned.launches, owned.lookups, owned.keys.requests] }

    init() throws {
        run = try .init(inputFile: true)
        let owned = run.base
        let root = owned.root.appendingPathComponent("library")
        config = VMConfig(id: "status-owned", name: "owned", displayName: "owned", backendKind: "hvf-engine",
            bootMode: "windows-hvf", bundlePath: root.appendingPathComponent("owned.bundle").path,
            runnerPath: "", launchSpecPath: "", handoffPath: "", sshKeyPath: "", sshUser: "",
            leasesPath: "", guestName: "owned", displayWidth: 1280, displayHeight: 720, installPending: false)
        let session = owned.session()
        self.session = session
        library = LibraryModel(rootURL: root, migrateLegacy: false,
            runtimeSessionFactory: { _ in session }, startsModelsAutomatically: false)
        XCTAssertTrue(library.hvfRuntimeSessions.session(for: config, libraryRoot: root) === session)
    }

    func status() throws -> NativeRuntimeSessionObservation {
        let digest = try NativeRuntimeConfigurationIdentity.digest(config: config)
        let values = try library.runtimeObservations(slug: config.slug, requestedConfigurationIdentity: digest)
        XCTAssertEqual(values.count, 1)
        let value = try XCTUnwrap(values.first)
        return value
    }

    @discardableResult
    func start() -> HvfOwnedRuntimeIdentity {
        run.bind(session)
        session.beginOwnedInputBoot()
        session.startPolling()
        return run.controller.identity
    }

    /// The runner, its cleanup `confirmed`, exits; the session has not polled yet. Synchronous, so its timer can't.
    func exitChild(confirmed: Bool = true) throws {
        if confirmed {
            run.controller.receive(.ready)
            run.controller.receive(.complete(failure: nil))
            run.controller.outputDidEnd()
        }
        try run.gate.fileHandleForWriting.close()
        run.process.waitUntilExit()
    }

    func clean() {
        run.controller.onChange = nil
        session.timer?.invalidate()
        run.clean()
    }
}
