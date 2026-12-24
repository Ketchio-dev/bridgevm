import Foundation

@MainActor
final class NativeRuntimeStopLedger {
    private struct Record {
        let vmID: String
        let target: NativeRuntimeStopTarget
        let ticket: HvfOwnedStopOperation
        let serial: Int
        /// Completed or unconfirmed: the CLI's wait has ended, so the record is history.
        @MainActor var finished: Bool { [.completed, .unconfirmed].contains(ticket.observation.phase) }
    }
    private let appInstanceID: String
    private let library: NativeRuntimeLibraryIdentity
    /// Finished records kept for status queries; the oldest are dropped. A stop is never refused for history.
    private let history: Int
    private var records: [String: Record] = [:]
    private var serial = 0

    init(appInstanceID: String, library: NativeRuntimeLibraryIdentity, history: Int = 256) {
        self.appInstanceID = appInstanceID; self.library = library; self.history = history
    }

    func process(_ request: NativeRuntimeControlRequest, retainsTarget: () -> Bool = { true },
                 admit: () throws -> HvfOwnedStopAdmission) throws -> NativeRuntimeControlResponse {
        guard request.target.appInstanceID == appInstanceID else { return reply(request, .ownerChanged, .ownerChanged) }
        if let known = records[request.operationID] {
            guard known.vmID == request.vmID, known.target == request.target else {
                return reply(request, .refused, .operationConflict)
            }
            return reply(request, record: known, disposition: request.operation == .stopStatus ? .status : .existing)
        }
        if request.operation == .stopStatus { return reply(request, .operationUnknown, .operationUnknown) }
        if let known = records.values.first(where: { $0.vmID == request.vmID && $0.target == request.target }), retainsTarget() {
            return reply(request, record: known, disposition: .existing)
        }
        let ticket: HvfOwnedStopOperation, disposition: NativeRuntimeControlResponse.Disposition
        do {
            switch try admit() {
            case .accepted(let value): ticket = value; disposition = .accepted
            case .existing(let value): ticket = value; disposition = .existing
            case .refused(let reason):
                return reply(request, .refused, reason == .operationConflict ? .stopInProgress
                    : reason == .supervisionUnavailable ? .unsupportedRuntime : .notOwned)
            }
        } catch let refused as NativeRuntimeStopRefused { return reply(request, .refused, refused) }
        let finished = records.filter { $0.value.finished }.sorted { $0.value.serial < $1.value.serial }
        for (id, _) in finished.prefix(max(0, finished.count - history + 1)) { records[id] = nil }
        serial += 1
        let record = Record(vmID: request.vmID, target: request.target, ticket: ticket, serial: serial)
        records[ticket.operationID.uuidString] = record
        return reply(request, record: record, disposition: disposition)
    }

    private func reply(_ request: NativeRuntimeControlRequest, record: Record,
                       disposition: NativeRuntimeControlResponse.Disposition) -> NativeRuntimeControlResponse {
        response(request, disposition: disposition, observation: .init(record.ticket.observation), refusal: nil, reason: nil)
    }

    private func reply(_ request: NativeRuntimeControlRequest, _ refusal: NativeRuntimeStopRefusal,
                       _ refused: NativeRuntimeStopRefused) -> NativeRuntimeControlResponse {
        response(request, disposition: .refused, observation: nil, refusal: refusal, reason: refused.reason)
    }

    private func response(_ request: NativeRuntimeControlRequest, disposition: NativeRuntimeControlResponse.Disposition,
                          observation: NativeRuntimeStopObservation?, refusal: NativeRuntimeStopRefusal?,
                          reason: String?) -> NativeRuntimeControlResponse {
        .init(schema: NativeRuntimeControlCodec.responseSchema, scope: NativeRuntimeControlCodec.scope,
              requestID: request.requestID, library: library, vmID: request.vmID, appInstanceID: appInstanceID,
              requestedOperationID: request.operationID, target: request.target,
              disposition: disposition, observation: observation, refusal: refusal, reason: reason)
    }
}
