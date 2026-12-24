import SwiftUI

/// Opt-in Retina resolution for the 2D virtio display. Live changes apply now and save on stop.
/// Turning it off again explicitly requests 100% because Windows remembers the previous scale.
struct HvfRetinaResolutionToggle: View {
    @ObservedObject var session: HvfEngineSession
    @Binding var setting: Bool?
    @State private var message: String?

    /// Host-only: it changes the size this app asks Windows for, so it is not locked while Windows runs,
    /// only while a start or another change is being prepared.
    var isDisabled: Bool {
        session.persistsLibraryPreferences && (session.hasPendingRuntimeStart || session.hasPendingRuntimeMutation)
    }

    var body: some View {
        Toggle("Retina resolution", isOn: Binding(get: { setting == true }, set: update))
            .accessibilityIdentifier("bridgevm.runtime.retina-resolution")
            .disabled(isDisabled)
            .help(Self.helpText(persists: session.persistsLibraryPreferences))
            .alert("Retina resolution", isPresented: Binding(
                get: { message != nil }, set: { if !$0 { message = nil } }
            )) {
                Button("OK") { message = nil }
            } message: {
                Text(message ?? "")
            }
    }

    static func caption(_ setting: Bool?) -> String {
        switch setting {
        case nil:
            "Windows keeps its own scaling. Retina is experimental and can use more CPU. Once enabled, turning it off requests 100% scaling on resize."
        case true:
            "Experimental: requests native pixels and 200% scaling on a Retina display. Very large windows use 100%. This can increase CPU usage."
        case false:
            "BridgeVM requests 100% scaling when the window resizes, overriding custom Windows scaling. Retina is experimental and can use more CPU."
        }
    }

    static func helpText(persists: Bool) -> String {
        "Experimental. On a Retina display, BridgeVM requests native pixels and 200% scaling. This can use more CPU. Older apps may look blurry until reopened. Very large windows use standard resolution. After you turn this on once, BridgeVM adjusts Windows scaling whenever the window resizes, even if you later turn it off (100% outside Retina mode). This overrides custom Windows scaling."
            + (persists ? " Changes apply at once. While Windows is running, BridgeVM saves them when it stops." : "")
    }

    /// On is `true`; off is `false` once it was set, and stays nil for a VM that never set it.
    static func saved(_ current: Bool?, enabled: Bool) -> Bool? {
        enabled ? true : current.map { _ in false }
    }

    private func update(_ enabled: Bool) {
        let result = session.applyRetinaResolutionToggle(enabled, current: setting)
        setting = result.setting
        message = result.message
    }
}

extension HvfEngineSession {
    /// What the toggle holds afterwards: vm.json's value for a library VM, plus any message.
    func applyRetinaResolutionToggle(_ enabled: Bool, current: Bool? = nil,
        publish: RegistrationPublish = { VMRegistrationWriter.commit($0, to: $1) }) -> (setting: Bool?, message: String?) {
        guard persistsLibraryPreferences else { return (HvfRetinaResolutionToggle.saved(current, enabled: enabled), nil) }
        let change: HvfHostSettingLiveSave.Change = {
            $0.retinaResolution = HvfRetinaResolutionToggle.saved($0.retinaResolution, enabled: enabled)
        }
        if let slug = HvfHostSettingLiveSave.liveSlug(self) {
            config.retinaResolution = HvfRetinaResolutionToggle.saved(config.retinaResolution, enabled: enabled)
            // What this run ends with: on then off is `false` even while vm.json still says never set.
            let next = config.retinaResolution
            HvfHostSettingLiveSave.record("Retina resolution", for: slug) { $0.retinaResolution = next }
            displayResizeSettingChanged() // Windows gets the window's size at the new scale now
            return (config.retinaResolution, nil)
        }
        let message = HvfHostSettingLiveSave.saveNow("Retina resolution", session: self, publish: publish, change: change)
        return (config.libraryContext?.config.retinaResolution, message)
    }
}
