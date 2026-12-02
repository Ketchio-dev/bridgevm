import Foundation

@MainActor
final class NativeInstallOperationStore {
    enum Admission {
        case accepted(NativeInstallOperation)
        case existing(NativeInstallOperation)
        case refused(NativeInstallControlRefusal)
    }

    private let capacity: Int
    /// One operation per VM ID: the app installs that VM's current saved configuration.
    var records: [String: NativeInstallOperation] = [:]

    init(capacity: Int = 256) { self.capacity = capacity }

    func reserve(vmID: String, operationID: UUID, bundlePath: String? = nil,
                 now: Double = ProcessInfo.processInfo.systemUptime) -> Admission {
        if let known = records[vmID] {
            if known.operationID == operationID || known.reservesWork { return .existing(known) }
        } else if !makeRoomForOperation() {
            return .refused(.ledgerFull)
        }
        let operation = NativeInstallOperation(operationID: operationID, acceptedUptime: now,
            admittedBundle: bundlePath.flatMap { NativeRuntimeFileIdentity(directoryAt: $0) })
        records[vmID] = operation
        return .accepted(operation)
    }

    func operation(vmID: String) -> Result<NativeInstallOperation, NativeInstallControlRefusal> {
        records[vmID].map { .success($0) } ?? .failure(.targetUnavailable)
    }

    /// An install started in the window: the CLI follows and cancels it as one of its own.
    func adopt(vmID: String, session: HvfWindowsInstallSession,
               now: Double = ProcessInfo.processInfo.systemUptime) {
        guard session.stage != .idle, session.stage != .done, records[vmID]?.session !== session,
              records[vmID]?.reservesWork != true else { return }
        // GUI work is already running; tracking it must not depend on CLI ledger admission.
        if records[vmID] == nil { _ = makeRoomForOperation() }
        let operation = NativeInstallOperation(operationID: UUID(), acceptedUptime: now,
            admittedBundle: session.admittedBundle)
        operation.adopt(session)
        records[vmID] = operation
    }

    func complete(vmID: String, session: HvfWindowsInstallSession) {
        records[vmID]?.complete(session)
    }

    private func makeRoomForOperation() -> Bool {
        // Completed installs are app-instance history, not live work or pending retry results.
        while records.count >= capacity {
            guard let oldest = records.lazy.filter({ $0.value.isCompleted }).min(by: {
                $0.value.acceptedUptime < $1.value.acceptedUptime
            }) else { return false }
            records[oldest.key] = nil
        }
        return true
    }
}

extension NativeInstallOperationStore {
    func isActive(vmID: String, excluding operation: NativeInstallOperation?) -> Bool {
        guard let current = records[vmID], current !== operation else { return false }
        return current.reservesWork
    }
}

extension NativeInstallOperationStore {
    func discardStaleCompletion(vmID: String, config: VMConfig?) {
        if let operation = records[vmID], operation.isCompleted, !operation.matchesCompletedTarget(config) {
            records[vmID] = nil
        }
    }

    func reconcile(with configs: [VMConfig]) {
        let saved = Dictionary(configs.map { ($0.slug, $0) }, uniquingKeysWith: { first, _ in first })
        records = records.filter { slug, operation in
            let config = saved[slug]
            if operation.isCompleted { return operation.matchesCompletedTarget(config) }
            return operation.reservesWork || (config?.engineKind == .hvfEngine && config?.installPending == true)
        }
    }
}
