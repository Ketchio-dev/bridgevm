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
        switch (request.schema, request.cpuCount, request.memoryMiB, request.networkEnabled,
                request.durableDiskWritesEnabled, request.startWithBridgeVM, request.guestResolution) {
        case let (.resources, cpus?, memory?, nil, nil, nil, nil):
            guard NativeRuntimeSettingsRequest.supported(cpuCount: cpus, memoryMiB: memory, keeping: saved)
            else { return .hostResourceLimit }
            unchanged = saved.hvfCPUs == cpus && saved.hvfRAMMiB == memory
            apply = { session, publish in
                let result = session.applyResources(memMiB: memory, cpus: cpus, publish: publish)
                return result.message == nil && result.memMiB == memory && result.cpus == cpus
            }
        case let (.network, nil, nil, enabled?, nil, nil, nil):
            unchanged = (saved.networkEnabled ?? true) == enabled
            apply = { session, publish in
                let result = session.applyNetworkToggle(enabled, publish: publish)
                return result.message == nil && result.isOn == enabled && session.config.virtioNet == enabled
            }
        case let (.durableDiskWrites, nil, nil, nil, enabled?, nil, nil):
            unchanged = (saved.durableDiskWritesEnabled ?? false) == enabled
            apply = { session, publish in
                let result = session.applyDurableDiskWritesToggle(enabled, publish: publish)
                return result.message == nil && result.isOn == enabled && session.config.durableDiskWrites == enabled
            }
        case let (.resolution, nil, nil, nil, nil, nil, mode?):
            guard NativeRuntimeSettingsRequest.resolutionChoices.contains(mode) else { throw NativeRuntimeError.invalidMessage }
            guard HvfOpenFilesAtLaunch.libraryStarted else { return .modelUnavailable }
            let value = mode == "auto" ? nil : mode
            // Compare the raw override: an unrecognized saved value is omitted by settings,
            // but still passed to the runner until the user explicitly clears it.
            unchanged = saved.guestResolution == value
            apply = { session, publish in
                let result = session.applyGuestResolution(value, publish: publish)
                return result.message == nil && result.value == value && session.config.guestResolution == value
            }
        case let (.autoStart, nil, nil, nil, nil, enabled?, nil):
            // The model is published before this launch's automatic starts run. Don't let
            // a CLI save join that pass, even while another VM waits for a prompt.
            guard HvfOpenFilesAtLaunch.libraryStarted else { return .modelUnavailable }
            unchanged = (saved.startWithBridgeVM ?? false) == enabled
            apply = { session, publish in
                let message = session.setStartWithBridgeVM(enabled, publish: publish)
                return message == nil && session.startsWithBridgeVM == enabled
            }
        default: throw NativeRuntimeError.invalidMessage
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
