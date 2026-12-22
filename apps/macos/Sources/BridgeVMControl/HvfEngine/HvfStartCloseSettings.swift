import SwiftUI

/// This VM's general rows. The section is the sheet's General scroll target; making the section
/// itself conditional stops ⌘1 from reaching it, so only its rows depend on the library.
struct HvfStartCloseSettings: View {
    @ObservedObject var session: HvfEngineSession
    @ObservedObject var draft: HvfVMSettingsDraft
    @State private var message: String?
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
                Toggle("Start this VM when BridgeVM opens", isOn: Binding(
                    get: { session.startsWithBridgeVM },
                    set: { message = session.setStartWithBridgeVM($0) }))
                    .disabled(session.hasPendingRuntimeStart || session.hasPendingRuntimeMutation)
                Text("Hold Option while opening BridgeVM to skip automatic startup.")
                    .font(.caption).foregroundStyle(.secondary)
                if let message { Text(message).foregroundStyle(.secondary) }
            }
        }
    }
}

/// App-wide preferences: the header says once that they apply to every VM.
struct HvfAllVMsSettings: View {
    @ObservedObject var power = ControlAppPower.shared
    @AppStorage(ControlDisplayClose.preferenceKey) private var closeChoice = ""
    var body: some View {
        Section("All VMs") {
            Toggle("Keep Mac awake while Windows is running or installing", isOn: Binding(
                get: { power.enabled }, set: { power.setEnabled($0) }))
            Text("The display can still turn off, and closing the lid still puts the Mac to sleep.")
                .font(.caption).foregroundStyle(.secondary)
            Picker("When the VM window closes", selection: $closeChoice) {
                Text("Ask Each Time").tag("")
                ForEach([ControlDisplayCloseChoice.background, .pause, .suspend, .shutdown], id: \.rawValue) {
                    Text($0.title).tag($0.rawValue)
                }
            }
        }
    }
}
