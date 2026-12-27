import Foundation

typealias LibraryActionJob = @Sendable () async -> Void
typealias LibraryActionScheduler = @MainActor (@escaping LibraryActionJob) -> Void

enum LibraryFileAction { case deletion, clone, move }

@MainActor private enum LibraryBusy {
    static let unregistered = "This VM’s settings changed on disk. Press Command-K in the library window and choose Refresh Library, then try again."
    static let fileAction = "This VM is being deleted, duplicated or moved. Try again when the operation finishes."
    static let install = "Windows is being installed. Finish or cancel installation before trying again."
    static let runtime = "The VM is running, starting or shutting down. Wait until it is fully stopped, then try again."
    static let snapshot = HvfEngineSession.snapshotBusy
    static let diskGrow = "This VM’s disk is being expanded. Try again when that finishes."
    static let securityChip = "This VM’s TPM is being saved, restored or reset. Try again when that finishes."
    /// A running VM keeps the control it was observed with, so its new registration waits.
    static let staleControl = "This VM’s settings changed on disk while it was running. After it stops, press Command-K in the library window and choose Refresh Library, then try again."
}

extension LibraryModel {
    /// Why this VM is busy with file, install or runtime work, or nil.
    /// Shared by library file actions and runtime/install admission; the exclusions let an
    /// operation's own reservation pass its own check.
    func busyReason(
        slug: String, excluding reservation: (HvfEngineSession, UUID)? = nil,
        excludingWindowsInstall: HvfWindowsInstallSession? = nil
    ) -> String? {
        if deletingSlugs.contains(slug) || cloningSlugs.contains(slug) || movingSlugs.contains(slug) {
            return LibraryBusy.fileAction
        }
        if (windowsInstallSessions.isActive(slug: slug) && windowsInstallSessions.record(for: slug)?.session !== excludingWindowsInstall) || retainedControlStore.records.contains(where: {
            if case let .install(config, session) = $0.descriptor { return config.slug == slug && session.isRunning && session !== excludingWindowsInstall }
            return false
        }) {
            return LibraryBusy.install
        }
        guard runtimeWorkConflicts(slug: slug, excluding: reservation) else { return nil }
        // A stopped VM whose snapshot, disk or security chip is being changed is not running.
        let mutation = runtimeRecords(slug: slug).lazy.compactMap { record -> HvfRuntimeMutationKind? in
            if let (session, token) = reservation, record.session === session, session.matchesRuntimeReservation(token) { return nil }
            return record.session.mutationReservation?.kind
        }.first
        switch mutation {
        case .snapshot?: return LibraryBusy.snapshot
        case .diskGrow?: return LibraryBusy.diskGrow
        case .dataDiskImport?: return "This VM is importing a data disk. Try again when that finishes."
        case .dataDiskExport?: return "This VM’s data disk is being exported. Try again when that finishes."
        case .vtpmRecoveryExport?, .vtpmRecoveryRestore?, .vtpmReset?: return LibraryBusy.securityChip
        case nil: return LibraryBusy.runtime
        }
    }

    func libraryActionRefusal(for cfg: VMConfig) -> String? {
        guard vms.first(where: { $0.slug == cfg.slug }) == cfg else { return LibraryBusy.unregistered }
        if let busy = busyReason(slug: cfg.slug) { return busy }
        // A running VM's snapshot is still being written after the VM stops.
        if runtimeRecords(slug: cfg.slug).contains(where: \.session.preparingSnapshot) { return LibraryBusy.snapshot }
        return hasMismatchedCachedControlConfiguration(for: cfg) ? LibraryBusy.staleControl : nil
    }

    func libraryWorkRefusal(
        slug: String, excluding reservation: (HvfEngineSession, UUID)? = nil,
        excludingWindowsInstall: HvfWindowsInstallSession? = nil,
        owns: @MainActor (LibraryModel, VMConfig) -> Bool
    ) -> String? {
        guard let config = vms.first(where: { $0.slug == slug }) else { return LibraryBusy.unregistered }
        guard owns(self, config) else {
            return "The selected VM changed. Press Command-K in the library window and choose Refresh Library, then reopen its window."
        }
        return busyReason(slug: slug, excluding: reservation,
            excludingWindowsInstall: excludingWindowsInstall)
    }
}
