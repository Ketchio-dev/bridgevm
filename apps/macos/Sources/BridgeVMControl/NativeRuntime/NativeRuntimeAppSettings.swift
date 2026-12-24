import Foundation

extension NativeRuntimeSettingsRequest {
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

extension LibraryModel {
    /// On the owner's main actor, with the same session, save and UI rebind as Settings.
    func setPreference(_ request: NativeRuntimeSettingsRequest, context: NativeRuntimeRequestContext,
                       validateOwner: () throws -> Void) throws -> NativeRuntimeSettingsResponse.Outcome {
        let matches = vms.filter { $0.slug == request.vmID }
        guard matches.count == 1, let saved = matches.first,
              (try? NativeRuntimeConfigurationIdentity.digest(config: saved)) == request.savedDigest,
              VMLibrary.isCurrentRegistration(saved, rootURL: rootURL),
              !VMRelocationJournal.isPending(saved, rootURL: rootURL) else { return .configurationChanged }
        guard saved.engineKind == .hvfEngine, saved.installPending != true else { return .unsupportedTarget }
        let unchanged: Bool
        let apply: (HvfEngineSession, HvfEngineSession.RegistrationPublish) -> Bool
        // Require exactly one payload, then check it matches the explicit operation.
        let present = [request.cpuCount != nil || request.memoryMiB != nil, request.networkEnabled != nil,
                       request.durableDiskWritesEnabled != nil, request.startWithBridgeVM != nil,
                       request.guestResolution != nil, request.commandKeyMode != nil, request.retinaEnabled != nil,
                       request.hardwareCursorEnabled != nil]
        guard present.filter({ $0 }).count == 1 else { throw NativeRuntimeError.invalidMessage }
        switch request.schema {
        case .resources:
            guard let cpus = request.cpuCount, let memory = request.memoryMiB else { throw NativeRuntimeError.invalidMessage }
            guard NativeRuntimeSettingsRequest.supported(cpuCount: cpus, memoryMiB: memory, keeping: saved)
            else { return .hostResourceLimit }
            unchanged = saved.hvfCPUs == cpus && saved.hvfRAMMiB == memory
            apply = { session, publish in
                let result = session.applyResources(memMiB: memory, cpus: cpus, publish: publish)
                return result.message == nil && result.memMiB == memory && result.cpus == cpus
            }
        case .network:
            guard let enabled = request.networkEnabled else { throw NativeRuntimeError.invalidMessage }
            unchanged = (saved.networkEnabled ?? true) == enabled
            apply = { session, publish in
                let result = session.applyNetworkToggle(enabled, publish: publish)
                return result.message == nil && result.isOn == enabled && session.config.virtioNet == enabled
            }
        case .durableDiskWrites:
            guard let enabled = request.durableDiskWritesEnabled else { throw NativeRuntimeError.invalidMessage }
            unchanged = (saved.durableDiskWritesEnabled ?? false) == enabled
            apply = { session, publish in
                let result = session.applyDurableDiskWritesToggle(enabled, publish: publish)
                return result.message == nil && result.isOn == enabled && session.config.durableDiskWrites == enabled
            }
        case .resolution:
            guard let mode = request.guestResolution, NativeRuntimeSettingsRequest.resolutionChoices.contains(mode)
            else { throw NativeRuntimeError.invalidMessage }
            guard HvfOpenFilesAtLaunch.libraryStarted else { return .modelUnavailable }
            let value = mode == "auto" ? nil : mode
            // Compare the raw override: an unrecognized saved value is omitted by settings,
            // but still passed to the runner until the user explicitly clears it.
            unchanged = saved.guestResolution == value
            apply = { session, publish in
                let result = session.applyGuestResolution(value, publish: publish)
                return result.message == nil && result.value == value && session.config.guestResolution == value
            }
        case .autoStart:
            guard let enabled = request.startWithBridgeVM else { throw NativeRuntimeError.invalidMessage }
            // The model is published before this launch's automatic starts run. Don't let
            // a CLI save join that pass, even while another VM waits for a prompt.
            guard HvfOpenFilesAtLaunch.libraryStarted else { return .modelUnavailable }
            unchanged = (saved.startWithBridgeVM ?? false) == enabled
            apply = { session, publish in
                let message = session.setStartWithBridgeVM(enabled, publish: publish)
                return message == nil && session.startsWithBridgeVM == enabled
            }
        case .retina:
            guard let enabled = request.retinaEnabled else { throw NativeRuntimeError.invalidMessage }
            guard HvfOpenFilesAtLaunch.libraryStarted else { return .modelUnavailable }
            guard HvfEngineConfig.virtioGpu2d(for: saved) else { return .unsupportedTarget }
            // Off leaves an unset preference alone. After On, Off explicitly requests 100%.
            let value = HvfRetinaResolutionToggle.saved(saved.retinaResolution, enabled: enabled)
            unchanged = saved.retinaResolution == value
            apply = { session, publish in
                let result = session.applyRetinaResolutionToggle(enabled, publish: publish)
                return result.message == nil && result.setting == value && session.config.retinaResolution == value
                    && session.config.libraryContext?.config.retinaResolution == value
            }
        case .hardwareCursor:
            guard let enabled = request.hardwareCursorEnabled else { throw NativeRuntimeError.invalidMessage }
            guard HvfOpenFilesAtLaunch.libraryStarted else { return .modelUnavailable }
            guard HvfHardwareCursorToggle.isShown(saved) else { return .unsupportedTarget }
            // Settings removes the key for On, even if an older registration explicitly stored true.
            let value: Bool? = enabled ? nil : false
            unchanged = saved.hardwareCursor == value
            apply = { session, publish in
                let result = session.applyHardwareCursorToggle(enabled, publish: publish)
                return result.message == nil && result.isOn == enabled
                    && session.config.libraryContext?.config.hardwareCursor == value
            }
        case .commandKey:
            guard let raw = request.commandKeyMode, let mode = HvfCommandKeyMode(rawValue: raw)
            else { throw NativeRuntimeError.invalidMessage }
            guard HvfOpenFilesAtLaunch.libraryStarted else { return .modelUnavailable }
            // Settings removes the override for Mac shortcuts. Compare the raw value so an
            // explicit request repairs unrecognized values even though they map to Mac too.
            let value = mode == .mac ? nil : mode.rawValue
            unchanged = saved.commandKeyMode == value
            apply = { session, publish in
                let result = session.applyCommandKeyMode(mode, publish: publish)
                return result.message == nil && result.mode == mode && session.config.commandKeyMode == mode
                    && session.config.libraryContext?.config.commandKeyMode == value
            }
        }
        guard libraryActionRefusal(for: saved) == nil,
              !HvfWindowsInstallTransactionResidue.isPresent(saved, rootURL: rootURL),
              let session = hvfRuntimeDetailSession(for: saved), session.libraryPreferencesEditable,
              session.openSettingsSheets.isEmpty, session.config.libraryContext?.config == saved else { return .busy }
        guard !session.isSuspended else { return .suspended }
        // A failed save at stop can still be pending. Don't report a false no-op or
        // discard that choice in Settings' saveNow before publication is confirmed.
        if request.schema == .autoStart, HvfHostSettingLiveSave.preview(saved).startWithBridgeVM != saved.startWithBridgeVM {
            return .pendingSetting
        }
        if request.schema == .hardwareCursor, HvfDisplayDriverFlag.pending[saved.slug] != nil {
            return .pendingSetting
        }
        if request.schema == .commandKey || request.schema == .retina || request.schema == .hardwareCursor,
           HvfHostSettingLiveSave.pending[saved.slug] != nil {
            return .pendingSetting
        }
        if request.schema == .retina {
            guard session.config.offersRetinaResolution else { return .unsupportedTarget }
            guard session.config.retinaResolution == saved.retinaResolution else { return .configurationChanged }
            // Retrying a failed 3D enable will hide Retina. Keep its saved choice until then.
            if !unchanged, HvfDisplayDriverFlag.pending[saved.slug]?.use3D == true { return .pendingSetting }
        }
        let media = HvfMediaLeaseSession.finalMediaPaths(saved)
        guard [media.disk, media.vars].allSatisfy({ path in
            path.hasPrefix("/") && HvfWindowsSnapshotCommand.regularFile(URL(fileURLWithPath: path))
        }) else { return .mediaUnavailable }
        guard !Shell.isDiskHelperRunning(matching: media.disk) else { return .busy }
        // Settings skips the disk-process check on an effective no-op. Never report success
        // for a VM another process is running, even when the request would not write anything.
        if unchanged {
            guard !session.processIsRunning(media.disk) else { return .busy }
            return VMLibrary.isCurrentRegistration(saved, rootURL: rootURL) ? .unchanged : .configurationChanged
        }
        var published = false
        let confirmed = apply(session) { data, url in
            do {
                guard !session.isSuspended, VMLibrary.isCurrentRegistration(saved, rootURL: rootURL) else {
                    return .notPublished(NativeRuntimeError.snapshotUnavailable)
                }
                try validateOwner()
                try context.validateAdmission()
                let outcome = VMRegistrationWriter.commit(data, to: url)
                if case .notPublished = outcome { return outcome }
                published = true
                return outcome
            } catch { return .notPublished(error) }
        }
        guard published else { return .saveRefused }
        guard confirmed, session.config.libraryContext?.config == vms.first(where: { $0.slug == request.vmID }) else {
            return .unconfirmed
        }
        return .saved
    }
}
