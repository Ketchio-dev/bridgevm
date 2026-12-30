import Foundation

extension NativeRuntimeSetting {
    static let resolutionChoices = ["auto"] + HvfGuestResolutionPicker.resolutions

    static var cpuLimit: Int {
        min(HvfEngineConfig.supportedCPURange.upperBound, max(1, ProcessInfo.processInfo.activeProcessorCount - 1))
    }

    /// Only new values must match Create. Settings can save intermediate memory steps,
    /// and a VM moved from another Mac may already exceed this host's CPU limit.
    static func supported(cpuCount: Int, memoryMiB: Int, keeping saved: VMConfig) -> Bool {
        (cpuCount == saved.hvfCPUs || (1...cpuLimit).contains(cpuCount))
            && (memoryMiB == saved.hvfRAMMiB || CreateVMMemoryOptions.current.choicesMiB.contains(memoryMiB))
    }
}

extension HvfEngineSession {
    /// The save each control in Settings uses. Nil when vm.json holds the value.
    fileprivate func apply(_ setting: NativeRuntimeSetting, publish: RegistrationPublish) -> String? {
        switch setting {
        case let .resources(cpus, memory): return applyResources(memMiB: memory, cpus: cpus, publish: publish).message
        case .resolution(let mode): return applyGuestResolution(mode == "auto" ? nil : mode, publish: publish).message
        case .name(let name): return saveVMName(name, publish: publish)
        case .installerISO(let path, _): return applyInstallerISO(path, publish: publish)
        case .portForwards(let rules): return applyPortForwards(rules ?? "", publish: publish).message
        case .commandKey(let mode): return applyCommandKeyMode(.init(saved: mode), publish: publish).message
        case .toggle(.network, let on): return applyNetworkToggle(on, publish: publish).message
        case .toggle(.nestedVirtualization, let on): return applyNestedVirtualizationToggle(on, publish: publish).message
        case .toggle(.durableDiskWrites, let on): return applyDurableDiskWritesToggle(on, publish: publish).message
        case .toggle(.autoStart, let on): return setStartWithBridgeVM(on, publish: publish)
        case .toggle(.retina, let on): return applyRetinaResolutionToggle(on, publish: publish).message
        case .toggle(.hardwareCursor, let on): return applyHardwareCursorToggle(on, publish: publish).message
        }
    }
}

extension LibraryModel {
    /// On the owner's main actor, with the same session, save and UI rebind as Settings.
    func setPreference(vmID: String, savedDigest: String, _ setting: NativeRuntimeSetting) -> NativeRuntimeSettingOutcome {
        // The model is published before this launch's automatic starts run; a save must not join that pass.
        guard HvfOpenFilesAtLaunch.libraryStarted else { return .modelUnavailable }
        // Discover a VM registered since launch, but never refresh past a mismatch on a known VM.
        if !vms.contains(where: { $0.slug == vmID }) { reload() }
        guard let saved = vms.first(where: { $0.slug == vmID }),
              (try? NativeRuntimeConfigurationIdentity.digest(config: saved)) == savedDigest,
              VMLibrary.isCurrentRegistration(saved, rootURL: rootURL),
              !VMRelocationJournal.isPending(saved, rootURL: rootURL) else { return .configurationChanged }
        guard saved.engineKind == .hvfEngine, saved.installPending != true else { return .unsupportedTarget }
        let hostSettingPending = HvfHostSettingLiveSave.pending[saved.slug] != nil
        let driverPending = hvfRuntimeSessions.existingSession(for: saved)?.pendingDisplayDriver ?? saved.waitingDisplayDriver
        // A failed save at stop can still be pending. Saving now would drop that choice or report a false no-op.
        var pending = false
        switch setting {
        case let .resources(cpus, memory):
            guard NativeRuntimeSetting.supported(cpuCount: cpus, memoryMiB: memory, keeping: saved)
            else { return .hostResourceLimit }
        case .toggle(.retina, let on):
            // Linux uses the 2D display but not Retina. Allow clearing a choice saved by older builds.
            guard !saved.isLinux || !on, HvfEngineConfig.virtioGpu2d(for: saved) else { return .unsupportedTarget }
            // Retrying a failed 3D enable will hide Retina. Keep its saved choice until then.
            pending = hostSettingPending || (driverPending?.use3D == true && (saved.retinaResolution ?? false) != on)
        case .toggle(.hardwareCursor, _):
            guard saved.virtioDisplayDriverInstalled == true else { return .unsupportedTarget }
            pending = hostSettingPending || driverPending != nil
        case .installerISO, .toggle(.nestedVirtualization, _):
            guard saved.isLinux else { return .unsupportedTarget }
        case .portForwards(let rules):
            if let rules, HvfPortForwards.parse(rules)?.isEmpty != false { return .saveRefused }
            pending = hostSettingPending
        case .commandKey, .toggle(.autoStart, _): pending = hostSettingPending
        case .resolution, .toggle, .name: break
        }
        guard libraryActionRefusal(for: saved) == nil,
              let session = hvfRuntimeDetailSession(for: saved), session.libraryPreferencesEditable,
              session.openSettingsSheets.isEmpty, session.config.libraryContext?.config == saved else { return .busy }
        guard !session.isSuspended else { return .suspended }
        guard !pending else { return .pendingSetting }
        let media = HvfMediaLeaseSession.finalMediaPaths(saved)
        // These two live only in the library, so they can be saved while the VM’s drive is away, as in Settings.
        let needsMedia: Bool
        switch setting {
        case .name, .toggle(.autoStart, _): needsMedia = false
        default: needsMedia = true
        }
        guard !needsMedia || [media.disk, media.vars].allSatisfy({ path in
            path.hasPrefix("/") && HvfWindowsSnapshotCommand.regularFile(URL(fileURLWithPath: path))
        }) else { return .mediaUnavailable }
        guard !Shell.isDiskHelperRunning(matching: media.disk), !session.processIsRunning(media.disk) else { return .busy }
        if case let .installerISO(path?, inspected) = setting {
            guard let inspected, NativeRuntimeSetting.InstallerFile(path) == inspected else { return .invalidInstallerISO }
        }
        var published = false
        let message = session.apply(setting) { data, url in
            let outcome = VMRegistrationWriter.commit(data, to: url)
            if case .notPublished = outcome {} else { published = true }
            return outcome
        }
        guard message == nil else { return published ? .unconfirmed : .saveRefused }
        return published ? .saved : .unchanged
    }
}
