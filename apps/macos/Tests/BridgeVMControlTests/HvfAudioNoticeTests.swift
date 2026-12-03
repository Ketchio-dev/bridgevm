import XCTest
@testable import BridgeVMControl

/// The VMM's audio failure lines (as printed to the run's log) reach the user as one sentence.
@MainActor
final class HvfAudioNoticeTests: XCTestCase {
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
        let output = "HDA CoreAudio output: off for this run, the Mac's audio output did not start (AudioQueueNewOutput failed with OSStatus -50 (0xffffffce)); Windows runs without sound, restart the VM to try again"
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
