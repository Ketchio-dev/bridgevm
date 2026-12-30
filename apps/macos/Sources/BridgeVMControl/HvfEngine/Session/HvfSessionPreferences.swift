import Foundation

/// Clipboard sync is two-way, so a library VM's choice is saved in vm.json (see
/// HvfLibraryPreferenceSave) and every start path launches with it.
extension HvfEngineSession {
    /// What the toggle shows afterwards: vm.json's value for a library VM, plus any message.
    func applyClipboardSyncToggle(_ enabled: Bool,
        publish: RegistrationPublish = { VMRegistrationWriter.commit($0, to: $1) }) -> (isOn: Bool, message: String?) {
        guard persistsLibraryPreferences else { config.clipboardSync = enabled; return (enabled, nil) }
        // While Windows runs the probe switches at once, and vm.json is saved at the stop.
        if let slug = HvfHostSettingLiveSave.liveSlug(self) {
            guard sendLiveControl("BVCLIPSYNC " + (enabled ? "on" : "off"), verb: "BVCLIPSYNC") else {
                return (config.clipboardSync, guestText("BridgeVM couldn’t change clipboard sharing while Windows runs. Shut down Windows, then try again."))
            }
            HvfHostSettingLiveSave.record("Share clipboard", for: slug) { $0.setSharesClipboard(enabled) }
            config.clipboardSync = enabled
            return (enabled, nil)
        }
        // Through saveNow, so a live choice whose save at the stop failed can't come back at the next stop.
        let message = HvfHostSettingLiveSave.saveNow("Share clipboard", session: self, publish: publish) {
            $0.setSharesClipboard(enabled)
        }
        config.clipboardSync = config.libraryContext?.config.sharesClipboard ?? true
        return (config.clipboardSync, message)
    }
}

/// The switches the next start reads. Each returns what the switch shows afterwards, vm.json's value for a
/// library VM, plus any message.
extension HvfEngineSession {
    private func applySwitch(_ setting: String, _ enabled: Bool, machine: Bool = false,
                             _ keyPath: WritableKeyPath<HvfEngineConfig, Bool>, saved: (VMConfig) -> Bool,
                             publish: RegistrationPublish, change: (inout VMConfig) -> Void) -> (isOn: Bool, message: String?) {
        guard persistsLibraryPreferences else { config[keyPath: keyPath] = enabled; return (enabled, nil) }
        let message = saveLibraryPreference(setting, machine: machine, publish: publish, change: change)
        if let file = config.libraryContext?.config { config[keyPath: keyPath] = saved(file) }
        return (config[keyPath: keyPath], message)
    }

    /// Absent means on. VM creation saves an explicit `true`, so turning a created VM's network back on
    /// restores its original bytes.
    func applyNetworkToggle(_ enabled: Bool,
        publish: RegistrationPublish = { VMRegistrationWriter.commit($0, to: $1) }) -> (isOn: Bool, message: String?) {
        applySwitch("Enable networking", enabled, machine: true, \.virtioNet, saved: { $0.networkEnabled ?? true }, publish: publish) {
            if ($0.networkEnabled ?? true) != enabled { $0.networkEnabled = enabled }
        }
    }

    func applySecondDisplayToggle(_ enabled: Bool,
        publish: RegistrationPublish = { VMRegistrationWriter.commit($0, to: $1) }) -> (isOn: Bool, message: String?) {
        applySwitch("Second display", enabled, machine: true, \.secondDisplay, saved: { $0.secondDisplayEnabled ?? false }, publish: publish) {
            $0.secondDisplayEnabled = enabled ? true : nil
        }
    }

    func applyCameraToggle(_ enabled: Bool,
        publish: RegistrationPublish = { VMRegistrationWriter.commit($0, to: $1) }) -> (isOn: Bool, message: String?) {
        applySwitch("USB camera", enabled, machine: true, \.cameraEnabled, saved: { $0.cameraEnabled ?? false }, publish: publish) {
            $0.cameraEnabled = enabled ? true : nil
        }
    }

    func applyGamepadToggle(_ enabled: Bool,
        publish: RegistrationPublish = { VMRegistrationWriter.commit($0, to: $1) }) -> (isOn: Bool, message: String?) {
        applySwitch("Gamepad", enabled, machine: true, \.gamepadEnabled, saved: { $0.gamepadEnabled ?? false }, publish: publish) {
            $0.gamepadEnabled = enabled ? true : nil
        }
    }

    func applyNestedVirtualizationToggle(_ enabled: Bool,
        publish: RegistrationPublish = { VMRegistrationWriter.commit($0, to: $1) }) -> (isOn: Bool, message: String?) {
        guard isLinuxGuest else { return (false, "Choose a Linux VM to use nested virtualization.") }
        return applySwitch("Nested virtualization", enabled, machine: true, \.nestedVirtualization,
                           saved: { $0.nestedVirtualizationEnabled ?? false }, publish: publish) {
            $0.nestedVirtualizationEnabled = enabled ? true : nil
        }
    }

    func applyDurableDiskWritesToggle(_ enabled: Bool,
        publish: RegistrationPublish = { VMRegistrationWriter.commit($0, to: $1) }) -> (isOn: Bool, message: String?) {
        applySwitch("Disk writes", enabled, \.durableDiskWrites, saved: { $0.durableDiskWritesEnabled ?? false }, publish: publish) {
            $0.durableDiskWritesEnabled = enabled ? true : nil
        }
    }

    func applyRollbackToggle(_ enabled: Bool,
        publish: RegistrationPublish = { VMRegistrationWriter.commit($0, to: $1) }) -> (isOn: Bool, message: String?) {
        // Settle a failed driver save against the disk that actually received the driver.
        if enabled != config.rollback, machineSettingsEditable,
           let reason = HvfDisplayDriverFlag.saveIfStopped(self, publish: publish) {
            return (config.rollback, reason)
        }
        let result = applySwitch("Discard changes", enabled, machine: true, \.rollback, saved: { $0.rollbackEnabled ?? false }, publish: publish) {
            $0.rollbackEnabled = enabled ? true : nil
        }
        // What a killed session left; with the mode off no start clears it. A suspended Windows continues on it.
        if !isSuspended, let saved = config.libraryContext?.config, saved.rollbackEnabled != true {
            HvfRollback.discardCopies(bundlePath: saved.bundlePath)
        }
        return result
    }

    /// Turning it on before macOS has asked lets macOS ask; `notify` gets the notice if the user then refuses.
    func applyMicrophoneToggle(_ enabled: Bool, permission: any HvfMicrophonePermission,
        publish: RegistrationPublish = { VMRegistrationWriter.commit($0, to: $1) },
        notify: @escaping @MainActor (String) -> Void) -> (isOn: Bool, message: String?) {
        let result = applySwitch("Microphone", enabled, \.microphoneEnabled, saved: { $0.microphoneEnabled ?? false }, publish: publish) {
            $0.microphoneEnabled = enabled ? true : nil
        }
        guard enabled, result.isOn else { return result }
        switch permission.status {
        case .authorized: return result
        case .denied: return (true, result.message ?? HvfMicrophoneNotice.denied)
        case .undetermined:
            permission.requestAccess { [weak self] granted in
                if !granted { notify(HvfMicrophoneNotice.denied) }
                self?.objectWillChange.send() // Settings' caption follows the answer
            }
            return result
        }
    }

    /// Off is saved as false; on removes the key, the registration of a VM that never changed it. The app
    /// writes it into Windows at the next start (HvfDisplayDriverHardwareCursor.swift).
    func applyHardwareCursorToggle(_ enabled: Bool,
        publish: RegistrationPublish = { VMRegistrationWriter.commit($0, to: $1) }) -> (isOn: Bool, message: String?) {
        let message = saveLibraryPreference("Pointer", publish: publish) { $0.hardwareCursor = enabled ? nil : false }
        return (guestHardwareCursorWanted, message)
    }

    /// On is `true`; off is `false` once it was set, because Windows remembers the previous scale and later
    /// starts must keep asking for 100%. It stays nil for a VM that never set it.
    func applyRetinaResolutionToggle(_ enabled: Bool,
        publish: RegistrationPublish = { VMRegistrationWriter.commit($0, to: $1) }) -> (setting: Bool?, message: String?) {
        // The value the switch shows, even if its save at the last stop failed.
        let next = enabled ? true : config.retinaResolution.map { _ in false }
        let change: HvfHostSettingLiveSave.Change = { $0.retinaResolution = next }
        guard persistsLibraryPreferences else { config.retinaResolution = next; return (next, nil) }
        if let slug = HvfHostSettingLiveSave.liveSlug(self) {
            config.retinaResolution = next
            HvfHostSettingLiveSave.record("Retina resolution", for: slug, change)
            displayResizeSettingChanged() // Windows gets the window's size at the new scale now
            return (next, nil)
        }
        let message = HvfHostSettingLiveSave.saveNow("Retina resolution", session: self, publish: publish, change: change)
        config.retinaResolution = config.libraryContext?.config.retinaResolution
        return (config.retinaResolution, message)
    }
}
