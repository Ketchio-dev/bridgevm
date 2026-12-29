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
    @Published private(set) var volume = 100
    @Published private(set) var request: (sentAt: TimeInterval, volume: Int?)?
    @Published var changeFailure: String?
    @Published private(set) var soundOff = false
    @Published private(set) var soundNotMoved = false
    @Published private(set) var microphoneOff = false

    var sliderVolume: Int { request?.volume ?? volume }

    func requested(at now: TimeInterval, volume: Int?) {
        request = (now, volume)
        changeFailure = nil
    }

    func expireChange(now: TimeInterval) {
        guard let request, now - request.sentAt >= 5 else { return }
        self.request = nil
        changeFailure = "BridgeVM couldn’t confirm the sound change. Check the VM’s sound before trying again."
    }

    func consume(_ line: String) {
        switch line {
        case "BVAUDIO muted=1", "BVAUDIO muted=0":
            muted = line == "BVAUDIO muted=1"
            request = nil
            changeFailure = nil
        case "BVAUDIO unavailable":
            request = nil
            changeFailure = "BridgeVM couldn’t change the VM’s sound. Check the audio output on your Mac."
        case _ where line.hasPrefix("BVAUDIO volume="):
            guard let level = Int(line.dropFirst("BVAUDIO volume=".count)), (0...100).contains(level) else { return }
            volume = level
            // An earlier reply during a drag must not pull the slider back.
            if request?.volume == level { request = nil }
            changeFailure = nil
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
        volume = 100
        request = nil
        changeFailure = nil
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
        return changeFailure
    }
}

extension HvfEngineSession {
    var canAdjustVolume: Bool {
        audioNotice.outputStarted && !audioNotice.soundOff
            && (audioNotice.request == nil || audioNotice.request?.volume != nil)
            && pauseAvailable && pause == .running && restartRequest == nil
    }

    var canMuteSound: Bool { canAdjustVolume && audioNotice.request == nil }

    /// A host playback control, not a key press. Never change the guest mixer or microphone.
    func setSoundMuted(_ muted: Bool) {
        guard canMuteSound, muted != audioNotice.muted else { return }
        changePlayback(muted ? "MUTE on" : "MUTE off")
    }

    func setPlaybackVolume(_ level: Int) {
        guard canAdjustVolume, (0...100).contains(level), level != audioNotice.sliderVolume else { return }
        changePlayback("VOLUME \(level)", volume: level)
    }

    private func changePlayback(_ command: String, volume: Int? = nil) {
        guard appendVMMControl(command) else {
            audioNotice.changeFailure = "Couldn’t send the sound change to the VM. Try again in a moment."
            return
        }
        audioNotice.requested(at: ownedStartNow(), volume: volume)
    }
}

struct HvfPlaybackVolume: View {
    @ObservedObject var session: HvfEngineSession
    @ObservedObject var audio: HvfAudioNotice

    var body: some View {
        if audio.outputStarted && !audio.soundOff {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Slider(value: Binding(get: { Double(audio.sliderVolume) },
                                          set: { session.setPlaybackVolume(Int($0.rounded())) }),
                           in: 0...100) { Text("Playback volume") }
                        .accessibilityValue("\(audio.sliderVolume)%")
                        .accessibilityIdentifier("bridgevm.runtime.sound.volume")
                        .disabled(!session.canAdjustVolume)
                    Text("\(audio.sliderVolume)%").monospacedDigit().frame(width: 50, alignment: .trailing)
                        .accessibilityHidden(true)
                    Button { session.setSoundMuted(!audio.muted) } label: {
                        Image(systemName: audio.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    }
                    .accessibilityLabel(audio.muted ? "Unmute Sound" : "Mute Sound")
                    .help(audio.muted ? "Unmute Sound" : "Mute Sound")
                    .disabled(!session.canMuteSound)
                }
                Text(audio.muted ? "Sound is muted. Unmute to hear this VM at the selected volume."
                     : "Only this VM’s sound on your Mac. Playback starts at 100% each time.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
