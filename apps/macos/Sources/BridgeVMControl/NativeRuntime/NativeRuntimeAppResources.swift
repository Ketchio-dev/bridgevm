import Foundation

extension NativeRuntimeResourcesRequest {
    static var cpuLimit: Int {
        min(HvfEngineConfig.supportedCPURange.upperBound, max(1, ProcessInfo.processInfo.activeProcessorCount - 1))
    }

    /// Only new values must match Create. Settings can save intermediate memory steps,
    /// and a VM moved from another Mac may already exceed this host's CPU limit.
    func supported(keeping saved: VMConfig) -> Bool {
        (cpuCount == saved.hvfCPUs || (1...Self.cpuLimit).contains(cpuCount))
            && (memoryMiB == saved.hvfRAMMiB || CreateVMMemoryOptions.current.choicesMiB.contains(memoryMiB))
    }
}

extension LibraryModel {
    /// On the owner's main actor, with the same session, save and UI rebind as the Settings steppers.
    func setResources(_ request: NativeRuntimeResourcesRequest, context: NativeRuntimeRequestContext,
                      validateOwner: () throws -> Void) -> NativeRuntimeResourcesResponse.Outcome {
        let matches = vms.filter { $0.slug == request.vmID }
        guard matches.count == 1, let saved = matches.first,
              (try? NativeRuntimeConfigurationIdentity.digest(config: saved)) == request.savedDigest,
              VMLibrary.isCurrentRegistration(saved, rootURL: rootURL),
              !VMRelocationJournal.isPending(saved, rootURL: rootURL) else { return .configurationChanged }
        guard saved.engineKind == .hvfEngine, saved.installPending != true else { return .unsupportedTarget }
        guard request.supported(keeping: saved) else { return .hostResourceLimit }
        guard libraryActionRefusal(for: saved) == nil,
              !HvfWindowsInstallTransactionResidue.isPresent(saved, rootURL: rootURL),
              let session = hvfRuntimeDetailSession(for: saved), session.libraryPreferencesEditable,
              session.openSettingsSheets.isEmpty, session.config.libraryContext?.config == saved else { return .busy }
        guard !session.isSuspended else { return .suspended }
        let media = HvfMediaLeaseSession.finalMediaPaths(saved)
        guard [media.disk, media.vars].allSatisfy({ path in
            path.hasPrefix("/") && HvfWindowsSnapshotCommand.regularFile(URL(fileURLWithPath: path))
        }) else { return .mediaUnavailable }
        guard !Shell.isDiskHelperRunning(matching: media.disk) else { return .busy }
        // applyResources skips the disk-process check on an effective no-op. Never report success
        // for a VM another process is running, even when the request would not write anything.
        if saved.hvfCPUs == request.cpuCount && saved.hvfRAMMiB == request.memoryMiB {
            guard !session.processIsRunning(media.disk) else { return .busy }
            return VMLibrary.isCurrentRegistration(saved, rootURL: rootURL) ? .unchanged : .configurationChanged
        }
        var published = false
        let result = session.applyResources(memMiB: request.memoryMiB, cpus: request.cpuCount) { data, url in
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
        guard result.message == nil, result.memMiB == request.memoryMiB, result.cpus == request.cpuCount,
              session.config.libraryContext?.config == vms.first(where: { $0.slug == request.vmID }) else {
            return .unconfirmed
        }
        return .saved
    }
}
