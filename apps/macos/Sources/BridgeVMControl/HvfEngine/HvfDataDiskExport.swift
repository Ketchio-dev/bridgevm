import Foundation

extension HvfEngineSession {
    /// The picker may outlive the registration, or an earlier disk under the same name.
    @discardableResult
    func exportDataDisk(_ name: String, identity: HvfDataDisks.Removal, to folder: URL) -> Task<Void, Never>? {
        guard dataDiskExport == nil else { return nil }
        guard let context = config.libraryContext, !storageRegistrationChanged,
              HvfDataDisks.names(context.config.dataDisks).contains(name), identity != .forget else {
            dataDiskExportStatus = Self.refreshStorage
            return nil
        }
        guard machineSettingsEditable, let reservation = reserveRuntimeMutation(kind: .dataDiskExport) else {
            dataDiskExportStatus = isSuspended ? resumeFirstNotice : "Shut down the VM and wait for other operations to finish before exporting a disk."
            return nil
        }
        let source = HvfDataDisks.url(name, bundlePath: context.config.bundlePath)
        let handle = HvfHelperProcess.CancelHandle(), repo = repoRoot
        dataDiskExport = handle
        dataDiskExportStatus = "Exporting \(name)…"
        return Task {
            var succeeded = false
            defer {
                dataDiskExport = nil
                finishRuntimeMutation(reservation)
                library?.finishVMPreparation(succeeded: succeeded)
            }
            guard validateRuntimeMutation(reservation), !storageRegistrationChanged else {
                dataDiskExportStatus = Self.refreshStorage
                return
            }
            do {
                let output = try await Task.detached(priority: .utility) {
                    try reservation.checkEffect()
                    let helper = try HvfWindowsSnapshotCommand.helper(in: repo)
                    return try HvfHelperProcess.$cancelHandle.withValue(handle) {
                        try HvfSavedSnapshotExport.copyDataDisk(source, identity: identity, to: folder,
                                                               context: context, helper: helper)
                    }
                }.value
                dataDiskExportStatus = "Exported “\(output.lastPathComponent)”. The original disk stays attached."
                succeeded = true
            } catch is HvfHelperProcess.Cancelled {
                dataDiskExportStatus = "Data disk export canceled."
            } catch {
                dataDiskExportStatus = HvfSavedSnapshotExport.message(for: error, dataDisk: true)
            }
        }
    }
}
