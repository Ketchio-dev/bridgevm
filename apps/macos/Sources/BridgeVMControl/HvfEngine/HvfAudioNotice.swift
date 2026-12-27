import SwiftUI

/// Sound or the microphone the VMM could not start on the Mac. The VM runs on without them and
/// prints one line to the run's log (hda_coreaudio.rs start_output, hda_microphone.rs supervise);
/// until this notice nothing else said so. Cleared at each run, and the microphone's once it opens.
@MainActor
final class HvfAudioNotice: ObservableObject {
    // hda_coreaudio.rs ENABLED: printed only after installing the output sink.
    private static let outputStartedLine = "HDA CoreAudio output: s16le 48000 Hz stereo, enabled"
    static let outputOffPrefix = "HDA CoreAudio output: off for this run"
    static let microphoneOffPrefix = "HDA capture: the Mac microphone did not start"
    static let microphoneOnPrefix = "HDA capture: the Mac microphone is on again"
    /// The output didn't move to a newly chosen or connected device; the VMM retries while Windows
    /// plays and says when sound plays again (hda_coreaudio_output.rs OUTPUT_NOT_OPEN, OUTPUT_MOVED).
    static let outputNotOpenPrefix = "HDA CoreAudio output: the Mac's current default output did not open"
    static let outputMovedPrefix = "HDA CoreAudio output: sound now plays on the Mac's current default output"
    @Published private(set) var outputStarted = false
    @Published private(set) var muted = false
    @Published private(set) var muteRequestedAt: TimeInterval?
    @Published var muteFailure: String?
    @Published private(set) var soundOff = false
    @Published private(set) var soundNotMoved = false
    @Published private(set) var microphoneOff = false

    func requestMute(at now: TimeInterval) {
        muteRequestedAt = now
        muteFailure = nil
    }

    func expireMute(now: TimeInterval) {
        guard let sent = muteRequestedAt, now - sent >= 5 else { return }
        muteRequestedAt = nil
        muteFailure = "BridgeVM couldn’t confirm the sound change. Check the VM’s sound before trying again."
    }

    func consume(_ line: String) {
        switch line {
        case "BVAUDIO muted=1", "BVAUDIO muted=0":
            muted = line == "BVAUDIO muted=1"
            muteRequestedAt = nil
            muteFailure = nil
        case "BVAUDIO unavailable":
            muteRequestedAt = nil
            muteFailure = "BridgeVM couldn’t change the VM’s sound. Check the audio output on your Mac."
        case Self.outputStartedLine: outputStarted = true
        default: break
        }
        if line.hasPrefix(Self.outputOffPrefix), !soundOff { soundOff = true }
        if line.hasPrefix(Self.outputNotOpenPrefix), !soundNotMoved { soundNotMoved = true }
        if line.hasPrefix(Self.outputMovedPrefix), soundNotMoved { soundNotMoved = false }
        if line.hasPrefix(Self.microphoneOffPrefix), !microphoneOff { microphoneOff = true }
        if line.hasPrefix(Self.microphoneOnPrefix), microphoneOff { microphoneOff = false }
    }

    func reset() {
        outputStarted = false
        muted = false
        muteRequestedAt = nil
        muteFailure = nil
        if soundOff { soundOff = false }
        if soundNotMoved { soundNotMoved = false }
        if microphoneOff { microphoneOff = false }
    }

    var text: String? {
        if soundOff {
            return "Windows has no sound this time because the Mac’s audio output didn’t start. Restart the VM to try again."
        }
        if soundNotMoved {
            return "Windows has no sound right now because the Mac’s current sound output didn’t open. BridgeVM keeps trying while Windows plays sound."
        }
        if microphoneOff {
            return "The Mac microphone didn’t start, so Windows is recording silence. BridgeVM keeps trying while Windows records."
        }
        return muteFailure
    }
}

extension HvfEngineSession {
    var canMuteSound: Bool {
        audioNotice.outputStarted && !audioNotice.soundOff && audioNotice.muteRequestedAt == nil
            && pauseAvailable && pause == .running && restartRequest == nil
    }

    /// A host playback control, not a key press. Never change the guest mixer or microphone.
    func setSoundMuted(_ muted: Bool) {
        guard canMuteSound, muted != audioNotice.muted else { return }
        guard appendVMMControl(muted ? "MUTE on" : "MUTE off") else {
            audioNotice.muteFailure = "Couldn’t send the sound change to the VM. Try again in a moment."
            return
        }
        audioNotice.requestMute(at: ownedStartNow())
    }
}
