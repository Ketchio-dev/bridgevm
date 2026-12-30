import Foundation

extension HvfEngineSession {
    var preparingSnapshot: Bool { mutationReservation?.kind == .snapshot || unreservedSnapshotOperations > 0 }

    static let snapshotBusy = "A snapshot operation is in progress. Try again when it finishes."

    /// Why a setting can't change now. During a snapshot Windows is already off, so not `stopFirst`.
    func settingsWait(_ stopFirst: String) -> String { mutationReservation?.kind == .snapshot ? Self.snapshotBusy : stopFirst }

    /// Settings can outlive the registration it was opened for. Switching library selection alone
    /// is fine; replacing that VM on disk or replacing its session is not.
    var storageRegistrationChanged: Bool {
        guard workAdmission != nil, let context = config.libraryContext else { return false }
        guard let library, library.hvfRuntimeSessions.owns(self, for: context.config),
              library.vms.contains(context.config) else { return true }
        return !VMLibrary.isCurrentRegistration(context.config, rootURL: context.rootURL)
    }

    nonisolated static let refreshStorage = "This VM’s settings changed. Close Settings, press Command-K in the library and choose Refresh Library, then reopen Settings."

    func checkSnapshotRegistration(_ configuration: HvfEngineConfig) throws {
        if storageRegistrationChanged || configuration.libraryContext != config.libraryContext {
            throw HvfWindowsSnapshotCommand.failure(Self.refreshStorage, .registrationChanged)
        }
    }

    /// Creates or restores the stopped VM's powered-off snapshot under a runtime-mutation
    /// reservation, rechecked before every file and helper effect. A failure's technical detail goes
    /// to the event feed; the card shows HvfWindowsSnapshotModel.message for it.
    @discardableResult
    func runSnapshot(_ operation: HvfWindowsSnapshotCommand.Operation, configuration: HvfEngineConfig,
                     target: URL? = nil, name: String? = nil, savingCurrent: Bool = false) async throws -> String? {
        do {
            try checkSnapshotRegistration(configuration)
            if operation == .delete { return try await deleteSnapshot(configuration: configuration, target: target) }
            if operation == .create, liveSnapshotAvailable, configuration == config {
                return try await createLiveSnapshot(name: name).warning
            }
            return try await snapshotUnderReservation(operation, configuration: configuration, target: target, name: name,
                                                      savingCurrent: savingCurrent)
        } catch {
            let detail = error as NSError
            append(.unknown("powered-off snapshot \(operation) failed (\(detail.domain) \(detail.code)): "
                + detail.localizedDescription))
            throw error
        }
    }

    /// A delete removes only that snapshot's folder, which a running VM never reads (it runs from its own
    /// disk, or a restored copy elsewhere in the bundle), so Windows may be running. A Quit waits for it.
    private func deleteSnapshot(configuration: HvfEngineConfig, target: URL?) async throws -> String? {
        let plan = try HvfWindowsSnapshotCommand.plan(config: configuration, repoRoot: repoRoot, operation: .delete, target: target)
        unreservedSnapshotOperations += 1
        defer {
            unreservedSnapshotOperations -= 1
            library?.finishVMPreparation(succeeded: true)
        }
        return try await HvfWindowsSnapshotCommand.run(.delete, plan: plan, checkAdmission: {
            try await self.checkSnapshotRegistration(configuration)
        })
    }

    private func snapshotUnderReservation(_ operation: HvfWindowsSnapshotCommand.Operation,
                                          configuration: HvfEngineConfig, target: URL?, name: String?,
                                          savingCurrent: Bool) async throws -> String? {
        typealias Command = HvfWindowsSnapshotCommand
        guard configuration == config else {
            throw Command.failure("settings edited on this page are not saved yet", .settingsUnsaved)
        }
        if isSuspended { throw Command.failure("The VM is suspended", .suspended) }
        guard let reservation = reserveRuntimeMutation(kind: .snapshot, configuration: configuration) else {
            throw Command.notStopped()
        }
        var succeeded = false
        defer {
            finishRuntimeMutation(reservation)
            library?.finishVMPreparation(succeeded: succeeded)
        }
        guard validateRuntimeMutation(reservation) else { throw Command.notStopped() }
        let plan = try Command.plan(config: reservation.configuration, repoRoot: repoRoot, operation: operation,
                                    target: target, name: name)
        let notice = try await Command.run(operation, plan: plan, savingCurrent: savingCurrent,
                                           progress: snapshotModel.diskReporter()) {
            guard await self.validateRuntimeMutation(reservation) else { throw Command.notStopped() }
            try await self.checkSnapshotRegistration(configuration)
            try reservation.checkEffect()
        }
        // A notice (the name could not be saved) still means the snapshot was made: a Quit
        // waiting for it goes ahead.
        succeeded = true
        // The restored disk is not the one a grow expanded, so its report no longer applies.
        if operation == .restore { diskGrowNotice = nil; diskExtendProblem = nil }
        return notice
    }
}
