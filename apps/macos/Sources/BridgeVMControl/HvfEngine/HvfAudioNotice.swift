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
    // The runner's child events and the log can arrive in either order across a restart.
    private(set) var helperGeneration: UInt64 = 0
    private(set) var outputStarted = false
    @Published private(set) var soundOff = false
    @Published private(set) var soundNotMoved = false
    @Published private(set) var microphoneOff = false

    func consume(_ line: String) {
        if line == Self.outputStartedLine { outputStarted = true }
        if line.hasPrefix(Self.outputOffPrefix), !soundOff { soundOff = true }
        if line.hasPrefix(Self.outputNotOpenPrefix), !soundNotMoved { soundNotMoved = true }
        if line.hasPrefix(Self.outputMovedPrefix), soundNotMoved { soundNotMoved = false }
        if line.hasPrefix(Self.microphoneOffPrefix), !microphoneOff { microphoneOff = true }
        if line.hasPrefix(Self.microphoneOnPrefix), microphoneOff { microphoneOff = false }
    }

    func reset(recreated: Bool = false) {
        helperGeneration = recreated ? helperGeneration + 1 : 0
        outputStarted = false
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
            return "The Mac microphone didn’t start, so Windows recorded silence. Windows tries again the next time an app starts recording."
        }
        return nil
    }
}

struct HvfAudioNoticeView: View {
    @ObservedObject var notice: HvfAudioNotice

    var body: some View {
        if let text = notice.text {
            Label(text, systemImage: "speaker.slash").font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("bridgevm.runtime.audio.notice")
        }
    }
}
