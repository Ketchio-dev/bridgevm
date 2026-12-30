import Foundation

enum FirstRunImportStage: Equatable, Sendable {
    case validating, copying
    case copyingDisk(percent: Int)
    /// The selected system disk being hashed by the native snapshot helper.
    case checkingDisk(percent: Int)
    /// A container disk becoming the bundle's RAW disk, with the percent converted.
    case converting(HvfImportedDiskFormat, percent: Int)
    case saving, readingLibrary, complete, cancelled

    /// Stages only move forward, even when a new stage starts at a lower percentage.
    var order: (Int, Int) {
        switch self {
        case .validating: return (0, 0)
        case .copying: return (1, 0)
        case .copyingDisk(let percent): return (1, percent)
        case .checkingDisk(let percent): return (2, percent)
        case .converting(_, let percent): return (3, percent)
        case .saving: return (4, 0)
        case .readingLibrary: return (5, 0)
        case .complete, .cancelled: return (6, 0)
        }
    }

    /// Cancel can stop a copy, disk check or conversion until saving starts.
    var canCancel: Bool { (1...3).contains(order.0) }

    /// Show the spinner until the helper reports a percentage.
    var conversionFraction: Double? {
        switch self {
        case let .copyingDisk(percent), let .checkingDisk(percent), let .converting(_, percent):
            return percent > 0 ? Double(percent) / 100 : nil
        default: return nil
        }
    }

    var label: String {
        switch self {
        case .validating: return "Checking input files…"
        case .copying: return "Copying VM files…"
        case .copyingDisk(let percent): return "Copying the system disk… \(percent)%"
        case .checkingDisk(let percent): return "Checking the system disk… \(percent)%"
        case .converting(let format, let percent): return format.conversionLabel(percent: percent)
        case .saving: return "Saving the VM to your library…"
        case .readingLibrary: return "Checking your library…"
        case .complete: return "The VM is ready in your library."
        case .cancelled: return "Import canceled"
        }
    }
}

enum FirstRunImportResult: Sendable {
    case committed(VMConfig)
    case failed(String)
    case publishedButUnsynced(VMConfig, String)
    /// The user chose Cancel; nothing was saved.
    case cancelled
}

typealias FirstRunImportOperation = @Sendable (FirstRunImport.Inputs, URL, URL,
    @escaping @Sendable (FirstRunImportStage) -> Void) -> FirstRunImportResult

struct FirstRunImportProgress {
    private(set) var operationID: UUID?
    private(set) var displayName: String?
    /// Another New VM sheet can replace the window's draft while this import runs.
    private(set) var retryDraft: NewVMDraft?
    private(set) var stage: FirstRunImportStage?
    private(set) var error: String?
    private(set) var publishedConfig: VMConfig?
    private(set) var savedWithNotice = false
    private var publicationWarning: String?
    /// Cancel stops this import's copy or conversion.
    private(set) var cancelHandle: HvfHelperProcess.CancelHandle?
    var isBusy: Bool { operationID != nil }
    var cancelledDraft: NewVMDraft? { stage == .cancelled ? retryDraft : nil }

    mutating func begin(displayName: String? = nil, draft: NewVMDraft? = nil) -> UUID {
        retryDraft = draft
        self.displayName = displayName
        error = nil
        cancelHandle = HvfHelperProcess.CancelHandle()
        stage = .validating
        let id = UUID()
        operationID = id
        return id
    }

    mutating func beginRecovery() {
        displayName = publishedConfig?.name
        operationID = UUID()
        stage = .readingLibrary
        // Keep the publication warning visible until explicit read-back succeeds.
    }

    mutating func advance(_ next: FirstRunImportStage, operation: UUID) {
        guard operationID == operation, stage.map({ next.order >= $0.order }) ?? true else { return }
        stage = next
    }

    mutating func finish(error: String?, publishedConfig: VMConfig? = nil, savedWithNotice: Bool = false) {
        operationID = nil
        cancelHandle = nil
        self.error = error
        self.publishedConfig = publishedConfig
        if error == nil || publishedConfig != nil { retryDraft = nil }
        self.savedWithNotice = savedWithNotice
        publicationWarning = publishedConfig == nil ? nil : error
        if error == nil || savedWithNotice { stage = .complete }
    }

    mutating func cancel() {
        operationID = nil
        cancelHandle = nil
        stage = .cancelled
    }

    mutating func recoveryFailed(_ message: String) {
        operationID = nil
        savedWithNotice = false
        error = [publicationWarning, message].compactMap { $0 }.joined(separator: "\n")
    }

    mutating func returnToInputs() { self = FirstRunImportProgress() }
}

extension LibraryModel {
    /// Accepted transactions outlive cancellation of their waiting UI task.
    @discardableResult
    func importExistingHvfVM(
        _ inputs: FirstRunImport.Inputs, draft: NewVMDraft? = nil,
        snapshotHelper: URL = HvfMediaImportHelper.bundled,
        worker: @escaping FirstRunImportOperation = {
            FirstRunImportWorker.run($0, libraryRoot: $1, snapshotHelper: $2, progress: $3)
        },
        adopt: ((VMConfig) -> Bool)? = nil
    ) async -> String? {
        guard !firstRunImportBusy else { return "An import is already in progress." }
        guard firstRunImport.publishedConfig == nil else { return firstRunImportError }
        guard !Task.isCancelled else { return "The import did not start." }
        let operation = firstRunImport.begin(displayName: inputs.displayName, draft: draft)
        let cancel = firstRunImport.cancelHandle
        let root = rootURL
        let result = await Task.detached(priority: .userInitiated) {
            HvfHelperProcess.$cancelHandle.withValue(cancel) {
                worker(inputs, root, snapshotHelper) { stage in
                    Task { @MainActor in self.firstRunImport.advance(stage, operation: operation) }
                }
            }
        }.value
        return finishFirstRunImport(result, adopt: adopt)
    }
}

extension LibraryModel {
    var firstRunImportBusy: Bool { firstRunImport.isBusy }
    var firstRunImportError: String? { firstRunImport.error }

    func finishFirstRunImport(_ result: FirstRunImportResult, adopt: ((VMConfig) -> Bool)?) -> String? {
        let error: String?
        var published: VMConfig?
        var savedWithNotice = false
        switch result {
        case .committed(let config):
            if let operation = firstRunImport.operationID {
                firstRunImport.advance(.readingLibrary, operation: operation)
            }
            let adopted = adopt?(config) ?? add(config)
            error = adopted ? HvfWindowsImportNotice.read(bundlePath: config.bundlePath) : "The VM was saved, but it did not appear in the library. Its files are safe. Choose Open Saved VM."
            savedWithNotice = adopted && error != nil
            published = error == nil ? nil : config
        case .publishedButUnsynced(let config, let message):
            published = config
            error = message
        case .failed(let message):
            error = message
        case .cancelled:
            firstRunImport.cancel()
            finishVMPreparation(succeeded: true) // A waiting quit can proceed; nothing was published.
            return nil
        }
        // The user may have selected another VM during the copy. The retry actions live only here.
        if error != nil { selectedID = Self.firstRunImportSelectionID }
        firstRunImport.finish(error: error, publishedConfig: published, savedWithNotice: savedWithNotice)
        finishVMPreparation(succeeded: error == nil)
        return error
    }

    /// Read-back confirms the registration can be loaded; it does not retry or
    /// claim the earlier directory sync. No source media or copying is involved.
    @discardableResult
    func recoverPublishedFirstRunImport(
        readback: @escaping @Sendable (VMConfig, URL) -> VMConfig? = { expected, root in
            VMLibrary.list(rootURL: root).first {
                $0.slug == expected.slug && $0.bundlePath == expected.bundlePath
            }
        }
    ) async -> String? {
        guard !firstRunImportBusy else { return "Checking the library…" }
        guard let expected = firstRunImport.publishedConfig else { return firstRunImportError }
        guard !Task.isCancelled else { return firstRunImportError }
        firstRunImport.beginRecovery()
        defer { finishVMPreparation(succeeded: firstRunImportError == nil) }
        let root = rootURL
        let persisted = await Task.detached(priority: .userInitiated) {
            readback(expected, root)
        }.value
        guard let persisted, add(persisted) else {
            selectedID = Self.firstRunImportSelectionID
            firstRunImport.recoveryFailed(
                "The saved VM could not be opened. Check the library folder and choose Open Saved VM again.")
            return firstRunImportError
        }
        firstRunImport.finish(error: nil)
        return nil
    }
}
