import Foundation
import XCTest
@testable import BridgeVMControl

/// The VMM's audio failure lines (as printed to the run's log) reach the user as one sentence.
@MainActor
final class HvfAudioNoticeTests: XCTestCase {
    func testMuteOnlyChangesAfterAHostReplyAndDoesNotChangeGuestInputOrMicrophone() throws {
        let f = try HvfOwnedRuntimeControllerTests.Fixture(inputFile: true); defer { f.clean() }
        let session = f.base.session()
        session.connectionState = .booting
        session.beginOwnedInputBoot()
        let display = HvfDisplayWindowState(session: session)
        let audio = session.audioNotice
        let log = HvfSessionRunLog()
        func read(_ lines: String...) {
            for event in log.events(in: lines) { session.handle(event) }
        }
        let file = URL(fileURLWithPath: session.config.evidenceDir).appendingPathComponent("input.ctl")
        func commands() throws -> String { try String(contentsOf: file, encoding: .utf8) }
        XCTAssertFalse(session.canMuteSound)
        read("HDA CoreAudio output: s16le 48000 Hz stereo, enabled", HvfAudioNotice.microphoneOffPrefix)
        XCTAssertTrue(HvfVirtualMachineMenuState(session: session).canMute)
        display.perform(.mute(true))
        display.perform(.mute(true))
        XCTAssertEqual(try commands(), "MUTE on\n")
        XCTAssertFalse(audio.muted || session.canMuteSound)
        read("BVAGENT CMD fixture exit=0", "BVAUDIO muted=1", "BVAGENT END fixture", "| BVAUDIO muted=1")
        XCTAssertFalse(audio.muted)
        read("BVAUDIO muted=1")
        XCTAssertTrue(HvfVirtualMachineMenuState(session: session).muted)
        XCTAssertTrue(audio.microphoneOff)
        display.perform(.mute(true)) // stale direction
        session.pause = .paused
        display.perform(.mute(false))
        XCTAssertEqual(try commands(), "MUTE on\n")
        session.pause = .running
        display.perform(.mute(false))
        XCTAssertEqual(try commands(), "MUTE on\nMUTE off\n")
        audio.expireChange(now: try XCTUnwrap(audio.request?.sentAt) + 6)
        XCTAssertNotNil(audio.changeFailure)
        XCTAssertTrue(audio.muted)
        read("BVAUDIO muted=0")
        XCTAssertNil(audio.changeFailure)
        XCTAssertFalse(audio.muted)
        read("BVAUDIO muted=1", "PSCI SYSTEM_RESET: reboot 1/3")
        XCTAssertTrue(audio.muted, "the same host sink is still installed")
        read(HvfGuestResetRecord.processRecreation)
        XCTAssertFalse(audio.muted || session.canMuteSound)
    }

    func testPlaybackVolumeKeepsTheLastDragTargetUntilTheHostReplies() throws {
        let f = try HvfOwnedRuntimeControllerTests.Fixture(inputFile: true); defer { f.clean() }
        let session = f.base.session()
        session.connectionState = .booting
        session.beginOwnedInputBoot()
        let audio = session.audioNotice
        let log = HvfSessionRunLog()
        func read(_ lines: String...) {
            for event in log.events(in: lines) { session.handle(event) }
        }
        session.setPlaybackVolume(45)
        read("HDA CoreAudio output: s16le 48000 Hz stereo, enabled")
        session.setPlaybackVolume(75)
        session.setPlaybackVolume(34)
        session.setPlaybackVolume(34)
        session.setPlaybackVolume(-1)
        read("BVAGENT CMD fixture exit=0", "BVAUDIO volume=99", "BVAGENT END fixture")
        XCTAssertEqual(audio.volume, 100)
        read("BVAUDIO volume=75")
        XCTAssertEqual(audio.volume, 75)
        XCTAssertEqual(audio.sliderVolume, 34)
        read("BVAUDIO volume=34")
        XCTAssertTrue(session.canMuteSound)
        XCTAssertEqual(audio.volume, 34)
        session.setSoundMuted(true)
        read("BVAUDIO muted=1")
        session.setPlaybackVolume(0)
        audio.expireChange(now: try XCTUnwrap(audio.request?.sentAt) + 6)
        XCTAssertEqual(audio.sliderVolume, 34, "time out to the last confirmed level")
        read("BVAUDIO volume=0")
        XCTAssertEqual(audio.volume, 0)
        XCTAssertTrue(audio.muted)
        let file = URL(fileURLWithPath: session.config.evidenceDir).appendingPathComponent("input.ctl")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "VOLUME 75\nVOLUME 34\nMUTE on\nVOLUME 0\n")
        read(HvfGuestResetRecord.processRecreation)
        XCTAssertEqual(audio.volume, 100)
        XCTAssertFalse(session.canAdjustVolume)
    }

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
        let handlers = NativeRuntimeAppHandlers(appInstanceID: "app", validateOwner: {}, library: { library })
        func startup(replacementFailed: Bool = false) throws -> String? {
            let status = try XCTUnwrap(try handlers.answer(.status(vmID: vm.slug, savedDigest: nil), expires: .infinity)
                as? NativeRuntimeResponse)
            let bytes = try NativeRuntimeSocket.encode(status)
            let decoded = try JSONDecoder().decode(NativeRuntimeResponse.self, from: bytes)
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
        f.controller.receive(.ready)
        f.controller.receive(.helperStarted(pid: 1235, generation: 0))
        XCTAssertEqual(try startup(), "not-requested")

        var launch = session.config; launch.audioEnabled = true // the editable session still says false
        let controller = HvfOwnedRunController(f.spawn(launch))
        session.ownedController = controller
        controller.receive(.ready)
        XCTAssertNil(try startup(), "The runner has not started a helper yet")
        controller.receive(.helperStarted(pid: 1235, generation: 0))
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
        controller.receive(.helperReaped)
        XCTAssertNil(try startup())
        controller.receive(.helperStarted(pid: 1236, generation: 1))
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
        XCTAssertEqual(session.audioNotice.text, "The Mac microphone didn’t start, so Windows is recording silence. BridgeVM keeps trying while Windows records.")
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
        XCTAssertEqual(session.audioNotice.text, "The Mac microphone didn’t start, so Windows is recording silence. BridgeVM keeps trying while Windows records.")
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
