import SwiftUI

struct HvfNetworkToggle: View {
    @ObservedObject var session: HvfEngineSession
    @Binding var isOn: Bool
    @State private var message: String?

    var isDisabled: Bool { session.persistsLibraryPreferences && !session.libraryPreferencesEditable }

    var body: some View {
        Toggle("Enable networking", isOn: Binding(get: { isOn }, set: update))
            .accessibilityIdentifier("bridgevm.runtime.network")
            .disabled(isDisabled)
            .help(session.persistsLibraryPreferences ? "Changes apply the next time this VM starts." : "")
            .settingAlert("Network settings", $message)
    }

    /// The toggle's action, also exercised by value tests without SwiftUI's private storage.
    func update(_ enabled: Bool) {
        let result = session.applyNetworkToggle(enabled)
        isOn = result.isOn
        message = result.message
    }
}
