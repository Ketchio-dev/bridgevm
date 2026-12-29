import SwiftUI

/// This VM's general rows. The section is the sheet's General scroll target; making the section
/// itself conditional stops ⌘1 from reaching it, so only its rows depend on the library.
struct HvfStartCloseSettings: View {
    @ObservedObject var session: HvfEngineSession
    @ObservedObject var draft: HvfVMSettingsDraft
    var body: some View {
        Section("General") {
            if session.persistsLibraryPreferences {
                TextField("VM name", text: $draft.name)
                    .onSubmit { draft.commitName() }
                    .disabled(!session.libraryPreferencesEditable)
                    .accessibilityIdentifier("bridgevm.runtime.settings.vm-name")
                if let message = draft.nameMessage {
                    Label(message, systemImage: "exclamationmark.triangle").font(.callout)
                }
                HvfSettingToggle(title: "Start this VM when BridgeVM opens", id: "auto-start", isOn: session.startsWithBridgeVM,
                    caption: "Hold Option while opening BridgeVM to skip automatic startup.",
                    enabled: session.canChange(.live)) { session.setStartWithBridgeVM($0) }
                HvfSettingToggle(title: "Show screen in library", id: "library-screen",
                    isOn: session.config.libraryContext?.config.libraryScreenPreview != nil,
                    caption: session.config.virtioGpu3d ? "Previews are unavailable with 3D graphics. Turn this off to delete a saved picture."
                        : "Shows the main screen and saves a small picture on this Mac at shutdown or suspend, except on temporary disks. Turn off to delete it.",
                    enabled: session.canChange(.saved) && (!session.config.virtioGpu3d || session.config.libraryContext?.config.libraryScreenPreview != nil)) {
                    session.setLibraryScreenPreview($0)
                }
            }
        }
    }
}

/// App-wide preferences: the header says once that they apply to every VM.
struct HvfAllVMsSettings: View {
    @ObservedObject var power = ControlAppPower.shared
    @AppStorage(ControlDisplayClose.preferenceKey) private var closeChoice = ""
    @AppStorage(HvfMinimizePause.preferenceKey) private var pauseOnMinimize = false
    @AppStorage(HvfCoveredPause.preferenceKey) private var pauseWhenCovered = false
    var body: some View {
        Section("All VMs") {
            HvfSettingToggle(title: "Keep Mac awake while a VM is running or installing", id: "keep-awake", isOn: power.enabled,
                caption: "The display can still turn off, and closing the lid still puts the Mac to sleep.") {
                power.setEnabled($0)
                return nil
            }
            HvfSettingToggle(title: "Pause when the VM window is minimized", id: "pause-on-minimize", isOn: pauseOnMinimize,
                caption: "Restore the window to resume. Background work stops while paused. Single-display VMs only, outside App Windows.") {
                pauseOnMinimize = $0
                return nil
            }
            HvfSettingToggle(title: "Pause after 5 minutes out of view", id: "pause-when-covered", isOn: pauseWhenCovered,
                caption: "Stops background work when the whole VM window is hidden or covered. Show it to resume. Single-display VMs only, outside App Windows.") {
                pauseWhenCovered = $0
                return nil
            }
            Picker("When the VM window closes", selection: $closeChoice) {
                Text("Ask Each Time").tag("")
                ForEach([ControlDisplayCloseChoice.background, .pause, .suspend, .shutdown], id: \.rawValue) {
                    Text($0.title).tag($0.rawValue)
                }
            }
        }
    }
}
