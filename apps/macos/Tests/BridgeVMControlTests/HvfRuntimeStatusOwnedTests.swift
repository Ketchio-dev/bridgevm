import Darwin
import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfRuntimeStatusOwnedTests: XCTestCase {
    func testOwnedObservationReadsRetainedConnectionWithoutConsumingLogs() throws {
        let f = try HvfRuntimeStatusOwnedFixture()
        defer { f.owned.clean() }
        f.owned.waitScript()
        guard case let .ownedLaunchAccepted(identity) = f.session.start(policy: .requireNew) else {
            return XCTFail("Expected a harmless owned child")
        }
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
            XCTAssertFalse(String(decoding: try NativeRuntimeCodec.encode(value), as: UTF8.self).contains("private-fixture-host"))
        }
        XCTAssertEqual(f.effects, effects)
        XCTAssertEqual(f.session.events, events)
        XCTAssertEqual(f.session.lastHeartbeatAge, heartbeat)
        XCTAssertEqual(try Data(contentsOf: log), unread)
        f.session.connectionState = .booting
        try f.owned.releaseChild()
        try f.waitForChildExit()
        f.session.poll()
        XCTAssertEqual(f.session.lastOwnedExit?.status, 0)
    }

    func testStatusDistinguishesAnAgentHelloFromTheCurrentBootsCommandService() async throws {
        let f = try HvfRuntimeStatusOwnedFixture()
        defer { f.owned.clean() }
        f.owned.waitScript()
        guard case .ownedLaunchAccepted = f.session.start(policy: .requireNew) else {
            return XCTFail("Expected a harmless owned child")
        }
        func check(_ state: String, _ started: Bool) throws {
            let value = try f.status()
            XCTAssertEqual(value.connectionState, state)
            let data = try NativeRuntimeCodec.encode(value)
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
        try f.owned.releaseChild()
        try await f.owned.observeExit(f.session)
    }

    func testPauseAndResumeReachCLIStatusWithoutChangingTheConnection() async throws {
        let f = try HvfRuntimeStatusOwnedFixture()
        defer { f.owned.clean() }
        let root = f.library.rootURL, id = f.config.slug
        XCTAssertTrue(VMLibrary.save(f.config, rootURL: root))
        let library = try NativeRuntimeLibraryHandle.open(rootURL: root, create: false)
        let owner = try NativeRuntimeOwner(library: library)
        defer { owner.close() }
        let appID = UUID().uuidString
        try owner.start { [model = f.library] request in
            try await NativeRuntimeAppObservation.response(request, library: library.identity,
                appInstanceID: appID, retainedModel: model)
        }
        f.owned.waitScript()
        guard case .ownedLaunchAccepted = f.session.start(policy: .requireNew) else {
            return XCTFail("Expected a harmless owned child")
        }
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
        try f.owned.releaseChild()
        try await f.owned.observeExit(f.session)
    }

    func testPauseControlCannotWriteToAStaleRunOrResumeAStoppingVM() throws {
        let f = try HvfRuntimeStatusOwnedFixture()
        defer { f.owned.clean() }
        f.owned.waitScript()
        guard case let .ownedLaunchAccepted(identity) = f.session.start(policy: .requireNew) else {
            return XCTFail("Expected a harmless owned child")
        }
        let app = UUID().uuidString, token = identity.token.uuidString, pid = identity.processID
        let input = f.session.config.runLogURL.deletingLastPathComponent().appendingPathComponent("input.ctl")
        let initial = try? Data(contentsOf: input)
        let library = NativeRuntimeControlTestSupport.library
        var currentOwner = true
        let router = NativeRuntimeAppControlRouter(appInstanceID: app, library: library, validateOwner: {
            if !currentOwner { throw NativeRuntimeError.ownerUnavailable }
        }, retainedModel: { f.library })
        func send(_ operation: NativeRuntimeControlRequest.Operation, owner: String = app, run: String = token,
                  process: Int32 = pid, deadline: Double = NativeRuntimeTransport.now + 1) throws -> NativeRuntimeControlResponse {
            let target = NativeRuntimeStopTarget(appInstanceID: owner, runToken: run, processID: process)
            let request = NativeRuntimeControlTestSupport.request(operation, target: target, vmID: f.config.slug)
            let response = try router.handle(request, context: .init(deadline: deadline))
            try NativeRuntimeControlCodec.validate(response, for: request)
            return response
        }
        XCTAssertEqual(try send(.pause, owner: UUID().uuidString).refusal, .ownerChanged)
        XCTAssertEqual(try send(.pause, run: UUID().uuidString).refusal, .refused)
        XCTAssertEqual(try send(.pause, process: pid + 1).refusal, .refused)
        XCTAssertThrowsError(try send(.pause, deadline: 0))
        currentOwner = false
        XCTAssertThrowsError(try send(.pause))
        currentOwner = true
        f.session.handle(.unknown("BVPAUSE paused"))
        let lock = try FileHandle(forWritingTo: input)
        XCTAssertEqual(flock(lock.fileDescriptor, LOCK_EX | LOCK_NB), 0)
        // A stuck reader must not stall the main actor and let an expired command run later.
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { try? lock.close() }
        XCTAssertEqual(try send(.resume).refusal, .refused)
        try lock.close()
        f.session.connectionState = .stopping
        XCTAssertEqual(try send(.resume).refusal, .refused)
        f.session.connectionState = .booting
        try f.owned.releaseChild()
        try f.waitForChildExit() // Process exited but the owning timer has not polled yet.
        XCTAssertEqual(try send(.resume).refusal, .refused)
        XCTAssertEqual(try? Data(contentsOf: input), initial)
        f.session.poll()
    }

    func testPauseDoesNotOverrideStartupShutdownOrFailure() throws {
        let f = try HvfRuntimeStatusOwnedFixture(readyForLaunch: false)
        defer { f.owned.clean() }
        f.session.handle(.unknown("BVPAUSE paused"))
        XCTAssertNil(try f.status().paused, "No retained process")
        f.owned.existingRuntime = true
        XCTAssertEqual(f.session.start(), .observedAttachment)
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
        defer { f.owned.clean() }
        f.owned.waitScript(exit: 23)
        guard case let .ownedLaunchAccepted(identity) = f.session.start(policy: .requireNew) else {
            return XCTFail("Expected a harmless owned child")
        }
        try f.owned.releaseChild()
        try f.waitForChildExit()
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
        XCTAssertEqual(terminal.lastOwnedExit?.status, 23); XCTAssertNil(terminal.graphicsMode)
        XCTAssertEqual(f.effects, effects)
    }

    func testAttachedObservationDoesNotClaimOwnershipOrProbeAgain() throws {
        let f = try HvfRuntimeStatusOwnedFixture(readyForLaunch: false)
        defer { f.owned.clean() }
        f.owned.existingRuntime = true
        XCTAssertEqual(f.session.start(), .observedAttachment)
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

    func testAttachedObservationKeepsPriorOwnedSignalExitAsHistoryOnly() throws {
        let f = try HvfRuntimeStatusOwnedFixture()
        defer { f.owned.clean() }
        f.owned.waitScript()
        guard case let .ownedLaunchAccepted(identity) = f.session.start(policy: .requireNew) else {
            return XCTFail("Expected a harmless owned child")
        }
        let child = try XCTUnwrap(f.owned.child)
        child.terminate()
        try f.waitForChildExit()
        f.session.poll()
        f.session.handle(.unknown("BVPAUSE paused")) // A stale record cannot pause an exited run.
        let exited = try f.status()
        XCTAssertEqual(exited.ownership, .ownedExitObserved)
        XCTAssertNil(exited.paused)
        XCTAssertEqual(exited.lastOwnedExit?.reason, "uncaughtSignal")
        XCTAssertEqual(exited.lastOwnedExit?.status, SIGTERM)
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
    let owned: HvfOwnedRuntimeFixture
    let config: VMConfig
    let session: HvfEngineSession
    let library: LibraryModel
    var effects: [Int] { [owned.launches, owned.lookups, owned.keys.requests] }

    init(readyForLaunch: Bool = true) throws {
        let owned = try HvfOwnedRuntimeFixture(readyForLaunch: readyForLaunch)
        self.owned = owned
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
        try NativeRuntimeCodec.validate(value, saved: .init(state: .present, digest: digest))
        return value
    }

    func waitForChildExit() throws {
        let child = try XCTUnwrap(owned.child)
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        // Keep the main actor occupied so the existing runtime timer cannot observe this exit first.
        while child.isRunning, ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        XCTAssertFalse(child.isRunning, "The exact harmless fixture child must exit within its deadline")
    }
}
