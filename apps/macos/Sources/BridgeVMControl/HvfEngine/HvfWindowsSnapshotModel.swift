import Foundation

/// Restore and delete capture the selected snapshot in their confirmation; create never replaces one.
/// Failures read as one plain sentence, with technical detail in the session event feed.
@MainActor
final class HvfWindowsSnapshotModel: ObservableObject {
    typealias Operation = HvfWindowsSnapshotCommand.Operation
    typealias Run = @MainActor (Operation) async throws -> String?

    /// The question before an operation that throws away the snapshot or the changes since it.
    struct Confirmation {
        let operation: Operation
        let label: String
        var live = false
        var mismatch: HvfSavedHardware?
        var saveFirst: Run?
        let run: Run

        var title: String {
            operation == .restore ? "Restore “\(label)”?" : "Delete “\(label)”?"
        }
        func message(hasDataDisks: Bool) -> String {
            guard operation == .restore else { return "You can’t undo this. The VM and its other snapshots stay as they are." }
            let warning = "Restoring replaces the system disk and boot settings. You’ll lose later changes, including any expansion of the system disk. Data disks and ISO files won’t change."
                + (saveFirst == nil ? "" : " To keep the current disk and boot settings in a new snapshot first, choose Save Current and Restore. If saving fails, BridgeVM won’t restore.")
            guard live else { return warning }
            let resources = mismatch.map { " This session needs \($0.description). Cancel and match those settings before restoring to resume it." } ?? ""
            if hasDataDisks {
                return warning + resources + " " + HvfLiveSnapshot.dataDiskWarning
            }
            return warning + (mismatch == nil ? " Windows may not resume if the VM’s hardware settings have changed." : resources)
        }
        var action: String { operation == .restore ? "Restore" : "Delete" }
    }

    @Published private(set) var busy = false {
        didSet { if !busy { diskPercent = nil; checkingBoth = false; operationID += 1 } }
    }
    @Published private(set) var diskPercent: Int?
    private var operationID = 0
    private var checkingBoth = false

    var diskStatus: String? {
        let title = checkingBoth ? "Checking the current and saved disks…" : "Checking the system disk…"
        return diskPercent.map { "\(title) \($0)%" }
    }

    /// A late update can't overwrite the result or jump ahead on the next operation.
    func diskReporter() -> @Sendable (Int) -> Void {
        let id = operationID
        return { [weak self] percent in
            Task { @MainActor [weak self] in
                guard let self, busy, id == operationID, percent > (diskPercent ?? 0) else { return }
                diskPercent = percent
            }
        }
    }
    @Published private(set) var checkHandle: HvfHelperProcess.CancelHandle?
    private(set) var exporting = false

    @Published private(set) var status: String? {
        didSet { waitingForFolder = false }
    }
    private var waitingForFolder = false
    @Published private(set) var failed = false
    @Published private(set) var listRevision = 0

    func requestListRefresh() { listRevision += 1 }

    /// Only a successful, current read resolves a missing-folder notice, not an operation warning.
    func didLoadList(revision: Int) {
        if waitingForFolder, revision == listRevision { clearResult() }
    }

    @discardableResult
    func create(run: @escaping Run) -> Task<Void, Never>? {
        start(.create, run)
    }

    func confirmation(for operation: Operation, snapshotDate: Date?, label: String? = nil, live: Bool = false,
                      mismatch: HvfSavedHardware? = nil, saveFirst: Run? = nil, run: @escaping Run) -> Confirmation? {
        guard !busy else { return nil }
        guard let snapshotDate else {
            status = Self.noSnapshot; failed = true
            return nil
        }
        return Confirmation(operation: operation, label: label ?? Self.dateText(snapshotDate), live: live, mismatch: mismatch,
                            saveFirst: operation == .restore ? saveFirst : nil, run: run)
    }

    func useResources(_ saved: HvfSavedHardware, session: HvfEngineSession) {
        guard !busy, session.persistsLibraryPreferences else { return }
        let result = session.applyResources(memMiB: saved.memoryMiB, cpus: saved.cpus)
        failed = result.message != nil
        status = result.message ?? "Set this VM to \(saved.description). Choose Restore to return to the snapshot."
    }

    func rename(_ snapshot: URL, to name: String, bundle: URL, session: HvfEngineSession? = nil) {
        if session?.storageRegistrationChanged == true {
            status = HvfEngineSession.refreshStorage; failed = true
            return
        }
        do {
            try HvfWindowsSnapshotStore.rename(snapshot, to: name, bundle: bundle)
            status = nil; failed = false
        } catch {
            if !FileManager.default.isReadableFile(atPath: bundle.path) {
                status = "BridgeVM can’t find this VM’s folder. Reconnect its drive before renaming the snapshot."
                waitingForFolder = true
            } else if (error as NSError).domain == HvfWindowsSnapshotCommand.errorDomain,
                      (error as NSError).code == HvfWindowsSnapshotCommand.Failure.snapshotGone.rawValue {
                status = "This snapshot no longer exists."
            } else {
                status = "The snapshot couldn’t be renamed. Check that the drive that holds the VM is connected and has free space."
            }
            failed = true
        }
        requestListRefresh()
    }

    @discardableResult
    func verify(_ entry: HvfWindowsSnapshotStore.Entry, session: HvfEngineSession,
                configuration: HvfEngineConfig) -> Task<Void, Never>? {
        readSaved(entry, session: session, configuration: configuration, exportingTo: nil)
    }

    @discardableResult
    func export(_ entry: HvfWindowsSnapshotStore.Entry, to folder: URL, session: HvfEngineSession,
                configuration: HvfEngineConfig) -> Task<Void, Never>? {
        readSaved(entry, session: session, configuration: configuration, exportingTo: folder)
    }

    @discardableResult
    func exportCurrent(to folder: URL, session: HvfEngineSession, configuration: HvfEngineConfig) -> Task<Void, Never>? {
        guard !busy else { return nil }
        guard let context = configuration.libraryContext, configuration == session.config, !session.storageRegistrationChanged else {
            failed = true; status = HvfEngineSession.refreshStorage
            return nil
        }
        guard session.machineSettingsEditable,
              let reservation = session.reserveRuntimeMutation(kind: .snapshot, configuration: configuration) else {
            failed = true
            status = session.isSuspended ? session.resumeFirstNotice : "Shut down the VM and wait for other operations before exporting the system disk."
            return nil
        }
        let handle = HvfHelperProcess.CancelHandle(), repo = session.repoRoot
        exporting = true; checkHandle = handle; busy = true; failed = false
        status = "Exporting the current system disk and boot settings…"
        return Task {
            var succeeded = false
            defer {
                exporting = false; checkHandle = nil; busy = false
                session.finishRuntimeMutation(reservation)
                session.library?.finishVMPreparation(succeeded: succeeded)
            }
            guard session.validateRuntimeMutation(reservation), !session.storageRegistrationChanged else {
                failed = true; status = HvfEngineSession.refreshStorage
                return
            }
            do {
                let output = try await Task.detached(priority: .utility) { [report = diskReporter()] in
                    let plan = try HvfWindowsSnapshotCommand.plan(config: configuration, repoRoot: repo, operation: .create)
                    return try HvfHelperProcess.$cancelHandle.withValue(handle) {
                        try HvfHelperProcess.$diskCheck.withValue(report) {
                            try HvfSavedSnapshotExport.copyCurrent(plan, to: folder, context: context, reservation: reservation)
                        }
                    }
                }.value
                succeeded = true
                status = "Exported the system disk and boot settings to “\(output.lastPathComponent)”. No data disks, memory or TPM state were copied."
            } catch is HvfHelperProcess.Cancelled {
                status = "System disk export canceled."
            } catch {
                failed = true
                status = session.storageRegistrationChanged ? HvfEngineSession.refreshStorage
                    : HvfSavedSnapshotExport.message(for: error, current: true)
            }
        }
    }

    /// Neither action needs the current pair. The VM can keep running, but Quit waits for the helper.
    private func readSaved(_ entry: HvfWindowsSnapshotStore.Entry, session: HvfEngineSession,
                           configuration: HvfEngineConfig, exportingTo folder: URL?) -> Task<Void, Never>? {
        guard !busy else { return nil }
        let handle = HvfHelperProcess.CancelHandle()
        exporting = folder != nil
        checkHandle = handle
        session.unreservedSnapshotOperations += 1
        busy = true; failed = false
        status = exporting ? "Exporting the saved disk and boot settings for “\(entry.label)”…"
            : "Checking “\(entry.label)”…"
        return Task {
            defer {
                exporting = false; checkHandle = nil; busy = false
                requestListRefresh()
                session.unreservedSnapshotOperations -= 1
                session.library?.finishVMPreparation(succeeded: true)
            }
            do {
                if handle.isCancelled { throw HvfHelperProcess.Cancelled(signal: SIGTERM) }
                try session.checkSnapshotRegistration(configuration)
                guard let bundle = HvfDiskGrow.bundle(config: configuration) else {
                    throw HvfWindowsSnapshotCommand.failure("No VM folder", .notLibraryVM)
                }
                let repo = session.repoRoot
                let context = configuration.libraryContext
                if exporting, let context, session.library?.fileOperationTitle(for: context.config.slug) != nil {
                    failed = true
                    status = "Wait for the library to finish working on this VM, then export again."
                    return
                }
                status = try await Task.detached(priority: .utility) { [report = diskReporter()] () throws -> String in
                    let target = try HvfWindowsSnapshotStore.validatedTarget(entry.url, bundle: bundle)
                    let helper = try HvfWindowsSnapshotCommand.helper(in: repo)
                    return try HvfHelperProcess.$cancelHandle.withValue(handle) {
                        if let folder {
                            guard let context,
                                  bundle.path == URL(fileURLWithPath: context.config.bundlePath).standardizedFileURL.path,
                                  !VMRelocationJournal.isPending(context.config, rootURL: context.rootURL) else {
                                throw HvfWindowsSnapshotCommand.failure(HvfEngineSession.refreshStorage, .registrationChanged)
                            }
                            let output = try HvfHelperProcess.$diskCheck.withValue(report) {
                                try HvfSavedSnapshotExport.copy(target, to: folder, context: context, helper: helper)
                            }
                            return "Exported “\(entry.label)” to “\(output.lastPathComponent)”. \(HvfSavedSnapshotExport.scope)"
                        }
                        let check = try HvfHelperProcess.$diskCheck.withValue(report) {
                            try HvfWindowsSnapshotCommand.verify(target, helper: helper)
                        }
                        return "The disk and boot settings for “\(entry.label)” match the manifest. \(check.detail) TPM state wasn’t checked."
                    }
                }.value
            } catch is HvfHelperProcess.Cancelled {
                status = exporting ? "Snapshot export canceled." : "Snapshot check canceled."
            } catch {
                failed = true
                let detail = error as NSError
                if session.storageRegistrationChanged || (detail.domain == HvfWindowsSnapshotCommand.errorDomain
                    && detail.code == HvfWindowsSnapshotCommand.Failure.registrationChanged.rawValue) {
                    status = HvfEngineSession.refreshStorage
                } else if exporting {
                    status = HvfSavedSnapshotExport.message(for: error)
                } else if detail.domain == HvfWindowsSnapshotCommand.errorDomain,
                          detail.code == HvfWindowsSnapshotCommand.Failure.live.rawValue {
                    status = detail.localizedDescription
                } else {
                    status = "Couldn’t verify “\(entry.label)”. Check the VM’s drive or choose another snapshot before restoring."
                }
            }
        }
    }

    func cancelCheck() { checkHandle?.cancel() }

    func clearResult() {
        guard !busy else { return }
        status = nil; failed = false
    }

    /// The user agreed to `confirmation`, the one the dialog showed.
    @discardableResult
    func confirm(_ confirmation: Confirmation, savingCurrent: Bool = false) -> Task<Void, Never>? {
        if savingCurrent {
            guard let save = confirmation.saveFirst else { return nil }
            return start(.restore, save, savingCurrent: true)
        }
        return start(confirmation.operation, confirmation.run)
    }

    private func start(_ operation: Operation, _ run: @escaping Run, savingCurrent: Bool = false) -> Task<Void, Never>? {
        guard !busy else { return nil }
        busy = true; failed = false
        checkingBoth = savingCurrent
        status = savingCurrent ? "Saving the current disk and boot settings, then restoring…"
            : operation == .create ? "Creating snapshot…" : operation == .restore ? "Restoring snapshot…" : "Deleting snapshot…"
        return Task {
            do {
                let notice = try await run(operation)
                status = notice ?? (operation == .create ? "Snapshot created" : operation == .restore ? "Snapshot restored" : "Snapshot deleted")
            } catch {
                let message = Self.message(for: error, operation: operation)
                let failedBeforeSaving = (error as NSError).domain == HvfWindowsSnapshotCommand.errorDomain
                    && (error as NSError).code == HvfWindowsSnapshotCommand.Failure.live.rawValue
                status = savingCurrent && !failedBeforeSaving
                    ? message + " Check the snapshot list for a new copy before trying again." : message
                failed = true
                waitingForFolder = (error as NSError).domain == HvfWindowsSnapshotCommand.errorDomain
                    && (error as NSError).code == HvfWindowsSnapshotCommand.Failure.missingMedia.rawValue
            }
            busy = false
            requestListRefresh()
        }
    }

    /// Use the Mac’s regional date and time preferences, including seconds for nearby snapshots.
    nonisolated static func dateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .long
        formatter.timeStyle = .medium
        return formatter.string(from: date)
    }

    nonisolated static let noSnapshot = "Create a snapshot before trying to restore one."

    /// One plain sentence: what happened and what to do. The helper's English (the Rust
    /// SnapshotError and io::Error texts) is matched for the failures that happen in practice;
    /// anything else gets the operation's general sentence.
    nonisolated static func message(for error: Error, operation: Operation) -> String {
        if let message = knownMessage(for: error, operation: operation) { return message }
        // A create can publish before naming, and a delete can leave the list before cleanup fails.
        switch operation {
        case .create:
            return "BridgeVM couldn’t confirm the save, so check the snapshot list for a new entry under its date."
        case .restore:
            return "BridgeVM couldn’t confirm the restore, so check the VM’s files before deciding whether to restore again."
        case .delete:
            return "BridgeVM couldn’t confirm the deletion, so check whether the snapshot is still listed."
        }
    }

    /// The sentence for a failure this matches, else nil (the CLI then keeps the helper's own text).
    nonisolated static func knownMessage(for error: Error, operation: Operation, discardChanges: Bool = false) -> String? {
        let error = error as NSError
        let action = operation == .create ? "creating a snapshot" : operation == .restore ? "restoring the snapshot" : "deleting the snapshot"
        let text = error.localizedDescription
        var failure: HvfWindowsSnapshotCommand.Failure?
        switch error.domain {
        case HvfWindowsSnapshotCommand.errorDomain: failure = .init(rawValue: error.code)
        case "BridgeVM.RuntimeMutation": failure = .notStopped
        default: break
        }
        if text.contains("media is in use") { failure = .notStopped } // the helper's writer-lease refusal
        switch failure {
        case .notStopped?:
            if discardChanges {
                return "Shutdown discards changes to the system disk. Copy important files outside the VM first, then shut down and wait for other operations to finish."
            }
            return "Shut down the VM and wait for other operations to finish before \(action)."
        case .live?:
            return text
        case .suspended?:
            return HvfSuspend.resumeFirst(discardChanges: discardChanges)
        case .settingsUnsaved?:
            return "Undo the pending settings changes or start the VM once to apply them before \(action)."
        case .registrationChanged?:
            return HvfEngineSession.refreshStorage
        case .missingMedia?:
            return "BridgeVM can’t find this VM’s folder. Reconnect its drive before \(action)."
        case .unavailablePair?:
            return "BridgeVM can’t access the VM’s system disk or boot settings. Check both files in the VM’s folder before \(action)."
        case .notLibraryVM?:
            return "Open the VM from the BridgeVM library to use snapshots."
        case .helperMissing?:
            return "Reinstall BridgeVM to restore a missing app component, then try \(action) again."
        case .unsafeFolder?:
            return "This VM’s “snapshots” folder, or a snapshot in it, was replaced by a file or link. Restore it as a normal folder, then try \(action) again."
        case .noSnapshot?:
            return noSnapshot
        case .snapshotGone?:
            return operation == .delete
                ? "This snapshot was already deleted."
                : "This snapshot no longer exists, so choose another one."
        case .helper?, nil:
            break
        }
        // exFAT and other drives without renamex_np(RENAME_SWAP): the first restore renames into place, and
        // each later one must swap the VM's disk folder with the restored copy (snapshot_pair.rs).
        if operation == .restore, text.contains("can't replace a snapshot in one step") {
            return "The drive that holds this VM can’t restore a snapshot again, so move the VM to an APFS drive and try again."
        }
        if text.contains("No space left on device")
            || (error.domain == NSCocoaErrorDomain && error.code == NSFileWriteOutOfSpaceError) {
            return "Free up space on the drive that holds the VM before \(action)."
        }
        if text.contains("does not match the hash") || text.contains("unusable snapshot manifest") {
            return operation == .create
                ? "The new snapshot failed verification, so create it again."
                : "This snapshot is damaged, so choose another snapshot to restore."
        }
        return nil
    }
}
