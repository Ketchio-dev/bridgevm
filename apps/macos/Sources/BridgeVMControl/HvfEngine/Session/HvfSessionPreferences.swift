import Foundation

/// Clipboard sync is two-way, so a library VM's choice is saved in vm.json (see
/// HvfLibraryPreferenceSave) and every start path launches with it.
extension HvfEngineSession {
    /// What the toggle shows afterwards: vm.json's value for a library VM, plus any message.
    func applyClipboardSyncToggle(_ enabled: Bool,
        publish: RegistrationPublish = { VMRegistrationWriter.commit($0, to: $1) }) -> (isOn: Bool, message: String?) {
        guard persistsLibraryPreferences else { return (enabled, nil) }
        // While Windows runs the probe switches at once, and vm.json is saved at the stop.
        if let slug = HvfHostSettingLiveSave.liveSlug(self) {
            guard sendLiveControl("BVCLIPSYNC " + (enabled ? "on" : "off"), verb: "BVCLIPSYNC") else {
                return (config.clipboardSync, "BridgeVM couldn’t change clipboard sharing while Windows runs. Shut down Windows, then try again.")
            }
            HvfHostSettingLiveSave.record("Share clipboard", for: slug) { $0.clipboardSyncEnabled = enabled ? nil : false }
            config.clipboardSync = enabled
            return (enabled, nil)
        }
        // Through saveNow, so a live choice whose save at the stop failed can't come back at the next stop.
        let message = HvfHostSettingLiveSave.saveNow("Share clipboard", session: self, publish: publish) {
            $0.clipboardSyncEnabled = enabled ? nil : false
        }
        return (config.libraryContext?.config.clipboardSyncEnabled ?? true, message)
    }

    /// Returns nil once vm.json holds `enabled`, otherwise the refusal or warning.
    /// `true` is saved as an absent key so re-enabled VMs match never-touched ones.
    func saveClipboardSyncPreference(_ enabled: Bool,
        publish: RegistrationPublish = { VMRegistrationWriter.commit($0, to: $1) }) -> String? {
        saveLibraryPreference("Share clipboard", publish: publish) { $0.clipboardSyncEnabled = enabled ? nil : false }
    }
}

/// A guest the user took offline stays offline on every start path: a library VM's
/// "Virtio net" choice is saved in vm.json (`networkEnabled`; absent means on).
extension HvfEngineSession {
    /// What the toggle shows afterwards: vm.json's value for a library VM, plus any message.
    func applyNetworkToggle(_ enabled: Bool,
        publish: RegistrationPublish = { VMRegistrationWriter.commit($0, to: $1) }) -> (isOn: Bool, message: String?) {
        guard persistsLibraryPreferences else { return (enabled, nil) }
        let message = saveNetworkPreference(enabled, publish: publish)
        return (config.libraryContext?.config.networkEnabled ?? true, message)
    }

    /// Writes only when the effective value changes. VM creation saves an explicit `true`,
    /// so turning a created VM's network back on restores its original bytes.
    func saveNetworkPreference(_ enabled: Bool,
        publish: RegistrationPublish = { VMRegistrationWriter.commit($0, to: $1) }) -> String? {
        saveLibraryPreference("Enable networking", machine: true, publish: publish) {
            if ($0.networkEnabled ?? true) != enabled { $0.networkEnabled = enabled }
        }
    }
}
