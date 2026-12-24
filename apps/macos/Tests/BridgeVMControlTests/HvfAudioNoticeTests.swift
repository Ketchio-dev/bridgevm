import Foundation
import XCTest
@testable import BridgeVMControl

/// The VMM's audio failure lines (as printed to the run's log) reach the user as one sentence.
@MainActor
final class HvfAudioNoticeTests: XCTestCase {
    func testAudioStartupTracksOnlyTheCurrentOwnedHelperAndItsHostRecords() throws {
        let f = try HvfOwnedRuntimeControllerTests.Fixture(inputFile: true); defer { f.clean() }
        let session = f.base.session()
        session.sleepPrevention = ControlAppPower(api: ControlSystemPowerAssertion(), enabled: false)
        session.connectionState = .booting
        let library = LibraryModel(rootURL: f.base.root, migrateLegacy: false, initialScan: .init(configs: [], issues: []),
            runtimeSessionFactory: { _ in session }, startsModelsAutomatically: false)
        let vm = VMConfig(id: "vm", name: "vm", displayName: "VM", backendKind: "hvf-engine",
            bundlePath: f.base.root.path, runnerPath: "", launchSpecPath: "", handoffPath: "", sshKeyPath: "",
            sshUser: "", leasesPath: "", guestName: "", displayWidth: 1280, displayHeight: 800)
        XCTAssertTrue(library.hvfRuntimeSessions.session(for: vm, libraryRoot: f.base.root) === session)
        let request = NativeRuntimeRequest(schema: NativeRuntimeCodec.requestSchema, operation: "status",
            requestID: UUID().uuidString, library: .init(canonicalPath: f.base.root.path, device: 1, inode: 2, uid: 3),
            vmID: vm.slug, savedConfiguration: .init(state: .missing, digest: nil))
        func startup(replacementFailed: Bool = false) throws -> String? {
            let status = try NativeRuntimeAppObservation.response(request, library: request.library,
                appInstanceID: UUID().uuidString, retainedModel: library)
            let bytes = try NativeRuntimeCodec.encode(status)
            let decoded = try NativeRuntimeCodec.decode(NativeRuntimeResponse.self, from: bytes, limit: 8192)
            try NativeRuntimeCodec.validate(decoded, for: request)
            XCTAssertEqual(decoded, status)
            XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("private diagnostic"))
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            let entry = try XCTUnwrap((json["sessions"] as? [[String: Any]])?.first)
            if replacementFailed { XCTAssertEqual(entry["audioOutputReplacementFailed"] as? Bool, true) }
            else { XCTAssertNil(entry["audioOutputReplacementFailed"]) }
            return entry["audioOutputStartup"] as? String
        }
        session.process = f.process
        session.ownedProcessIdentity = f.controller.identity
        session.ownedController = f.controller
        f.controller.receive(.message(try f.event("ready", sequence: 1)))
        f.controller.receive(.message(try f.event("helper-started", sequence: 2)))
        XCTAssertEqual(try startup(), "not-requested")

        var launch = session.config; launch.audioEnabled = true // the editable session still says false
        let controller = HvfOwnedRunController(identity: f.controller.identity, config: launch, process: f.process,
            manifestSHA256: String(repeating: "a", count: 64), channel: f.channel,
            guestShutdown: HvfOwnedGuestShutdown(path: launch.ctlFilePath))
        session.ownedController = controller
        controller.receive(.message(try f.event("ready", sequence: 1)))
        XCTAssertNil(try startup(), "The runner has not started a helper yet")
        controller.receive(.message(try f.event("helper-started", sequence: 2)))
        XCTAssertEqual(try startup(), "requested")
        let enabled = "HDA CoreAudio output: s16le 48000 Hz stereo, enabled"
        let off = "HDA CoreAudio output: off for this run, private diagnostic"
        let log = HvfSessionRunLog()
        func read(_ lines: String...) {
            for event in log.events(in: lines) { session.handle(event) }
        }
        read("BVAGENT CMD fixture exit=0", enabled)
        read(off, "BVAGENT END fixture", "| " + enabled, "| " + off, enabled + " extra")
        let file = launch.runLogURL
        try Data((enabled + "\r\n").utf8).write(to: file)
        XCTAssertEqual(try startup(), "requested", "Status must not read the log itself")
        for event in log.events(in: log.readLines(from: file)) { session.handle(event) }
        XCTAssertEqual(try startup(), "started")
        let failedMove = HvfAudioNotice.outputNotOpenPrefix + " (private diagnostic)"
        read("BVAGENT CMD fixture exit=0", failedMove, "BVAGENT END fixture", "| " + failedMove)
        XCTAssertEqual(try startup(), "started")
        read(failedMove, "PSCI SYSTEM_RESET: reboot 1/3")
        XCTAssertEqual(try startup(replacementFailed: true), "started", "Moving devices is not startup")
        read(HvfAudioNotice.outputMovedPrefix)
        XCTAssertEqual(try startup(), "started")
        read(failedMove)
        XCTAssertEqual(try startup(replacementFailed: true), "started")
        session.ownedProcessIdentity = .init(token: UUID(), processID: f.process.processIdentifier)
        XCTAssertNil(try startup(), "A retained controller for a different run is not evidence")
        session.ownedProcessIdentity = nil
        session.attachedToExistingProcess = true
        XCTAssertNil(try startup())
        session.attachedToExistingProcess = false
        session.ownedProcessIdentity = controller.identity
        controller.receive(.message(try f.event("helper-reaped", sequence: 3)))
        XCTAssertNil(try startup())
        controller.receive(.message(try f.decoded("childStarted", sequence: 4,
            "\"child\":{\"generation\":1,\"pid\":1236,\"role\":\"helper\"}")))
        XCTAssertNil(try startup(), "The log has not caught up to the replacement helper")
        read(HvfGuestResetRecord.processRecreation)
        XCTAssertFalse(session.audioNotice.soundNotMoved, "Replacement warnings belong to one helper")
        XCTAssertEqual(try startup(), "requested")
        read(failedMove)
        XCTAssertEqual(try startup(), "requested")
        read(off)
        XCTAssertEqual(try startup(), "failed")
        session.guiStartOperation = HvfGUIStartOperation(configuration: launch)
        XCTAssertNil(try startup())
        session.guiStartOperation = nil
        XCTAssertEqual(try startup(), "failed")
        try f.gate.fileHandleForWriting.close()
        f.process.waitUntilExit()
        XCTAssertNil(try startup(), "An exited runner can still have a retained controller")
    }

    func testAudioStartupRequiresAnActiveOwnerAndOlderReportsOmitIt() throws {
        let process = NativeRuntimeProcessObservation(token: UUID().uuidString, processID: 42)
        let saved = NativeRuntimeSavedConfiguration(state: .missing, digest: nil)
        var attached = NativeRuntimeSessionObservation(ownership: .attachedObservation, connectionState: "connected",
            acceptedConfigurationDigest: nil, configurationMatch: .unknown, ownedProcess: nil, lastOwnedExit: nil, graphicsMode: nil)
        let old = try NativeRuntimeCodec.encode(attached)
        XCTAssertFalse(String(decoding: old, as: UTF8.self).contains("audioOutputStartup"))
        XCTAssertFalse(String(decoding: old, as: UTF8.self).contains("audioOutputReplacementFailed"))
        let legacy = try NativeRuntimeCodec.decode(NativeRuntimeSessionObservation.self, from: old, limit: 8192)
        XCTAssertNil(legacy.audioOutputStartup)
        XCTAssertNil(legacy.audioOutputReplacementFailed)
        attached.audioOutputStartup = .started
        XCTAssertThrowsError(try NativeRuntimeCodec.validate(attached, saved: saved))
        var exited = NativeRuntimeSessionObservation(ownership: .owned, connectionState: "connected",
            acceptedConfigurationDigest: nil, configurationMatch: .unknown, ownedProcess: process,
            lastOwnedExit: .init(process: process, reason: "exit", status: 0), graphicsMode: nil)
        exited.audioOutputStartup = .requested
        XCTAssertThrowsError(try NativeRuntimeCodec.validate(exited, saved: saved))
    }

    func testAudioReplacementWarningRequiresTrueAndStarted() throws {
        let saved = NativeRuntimeSavedConfiguration(state: .missing, digest: nil)
        let session = NativeRuntimeSessionObservation(ownership: .owned, connectionState: "connected",
            acceptedConfigurationDigest: nil, configurationMatch: .unknown,
            ownedProcess: .init(token: UUID().uuidString, processID: 42), lastOwnedExit: nil, graphicsMode: nil)
        var row = try XCTUnwrap(JSONSerialization.jsonObject(with: NativeRuntimeCodec.encode(session)) as? [String: Any])
        func validate() throws {
            let data = try JSONSerialization.data(withJSONObject: row)
            let decoded = try NativeRuntimeCodec.decode(NativeRuntimeSessionObservation.self, from: data, limit: 8192)
            try NativeRuntimeCodec.validate(decoded, saved: saved)
        }
        row["audioOutputReplacementFailed"] = true
        XCTAssertThrowsError(try validate())
        for startup in ["requested", "not-requested", "failed", "unknown"] {
            row["audioOutputStartup"] = startup
            XCTAssertThrowsError(try validate())
        }
        row["audioOutputStartup"] = "started"
        try validate()
        for invalid in [false, 1, "true"] as [Any] {
            row["audioOutputReplacementFailed"] = invalid
            XCTAssertThrowsError(try validate())
        }
    }

    func testTheVMMsAudioFailureLinesBecomeANotice() throws {
        let f = try HvfOwnedRuntimeControllerTests.Fixture()
        defer { f.clean() }
        let session = HvfEngineSession(config: f.base.config, repoRoot: f.base.root) { _ in false }
        let lines = [
            "HDA CoreAudio output: s16le 48000 Hz stereo, enabled",
            "hda CoreAudio stats: frames_rendered=0 drops=0",
        ]
        for event in BvAgentEvent.parse(lines: lines) { session.handle(event) }
        XCTAssertNil(session.audioNotice.text)
        let mic = "HDA capture: the Mac microphone did not start (AudioQueueNewInput failed with OSStatus -50 (0xffffffce)); the guest microphone records silence"
        for event in BvAgentEvent.parse(lines: [mic]) { session.handle(event) }
        XCTAssertEqual(session.audioNotice.text, "The Mac microphone didn’t start, so Windows recorded silence. Windows tries again the next time an app starts recording.")
        // The next recording opened it: the notice goes (hda_microphone.rs supervise).
        for event in BvAgentEvent.parse(lines: ["HDA capture: the Mac microphone is on again"]) { session.handle(event) }
        XCTAssertNil(session.audioNotice.text)
        for event in BvAgentEvent.parse(lines: [mic]) { session.handle(event) }
        // Sound didn't move to a newly connected output: said until it plays again (hda_coreaudio_output.rs).
        let notOpen = "HDA CoreAudio output: the Mac's current default output did not open after the Mac's default output changed (AudioQueueNewOutput failed with OSStatus -50 (0xffffffce)); trying again while the guest plays"
        for event in BvAgentEvent.parse(lines: [notOpen]) { session.handle(event) }
        XCTAssertEqual(session.audioNotice.text, "Windows has no sound right now because the Mac’s current sound output didn’t open. BridgeVM keeps trying while Windows plays sound.")
        let moved = "HDA CoreAudio output: sound now plays on the Mac's current default output (the Mac's default output changed)"
        for event in BvAgentEvent.parse(lines: [moved]) { session.handle(event) }
        XCTAssertEqual(session.audioNotice.text, "The Mac microphone didn’t start, so Windows recorded silence. Windows tries again the next time an app starts recording.")
        let output = "HDA CoreAudio output: off for this run, the Mac's audio output did not start (AudioQueueNewOutput failed with OSStatus -50 (0xffffffce)); the VM will run without sound. Restart it to try again."
        for event in BvAgentEvent.parse(lines: [output]) { session.handle(event) }
        XCTAssertEqual(session.audioNotice.text, "Windows has no sound this time because the Mac’s audio output didn’t start. Restart the VM to try again.")
        session.resetObservedRuntimeState(clearEvents: true)
        XCTAssertNil(session.audioNotice.text, "a new run starts afresh")
    }
    /// The notice asks for a restart. Product runs recreate the VMM process at a Windows restart, which
    /// opens sound and the microphone again, so their notices go; an in-process reboot keeps them.
    func testAWindowsRestartThatRecreatesTheVMMClearsTheAudioNotice() throws {
        let f = try HvfOwnedRuntimeControllerTests.Fixture()
        defer { f.clean() }
        let session = HvfEngineSession(config: f.base.config, repoRoot: f.base.root) { _ in false }
        let off = "HDA CoreAudio output: off for this run, the Mac's audio output did not start (AudioQueueNewOutput failed with OSStatus -50 (0xffffffce)); Windows runs without sound, restart the VM to try again"
        for event in BvAgentEvent.parse(lines: [off, "PSCI SYSTEM_RESET: reboot 1/8"]) { session.handle(event) }
        XCTAssertNotNil(session.audioNotice.text, "an in-process reboot does not reopen the Mac output")
        let next = [HvfGuestResetRecord.processRecreation + "\r", "HDA CoreAudio output: s16le 48000 Hz stereo, enabled"]
        for event in BvAgentEvent.parse(lines: next) { session.handle(event) }
        XCTAssertNil(session.audioNotice.text)
    }
}
