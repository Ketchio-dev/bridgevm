import Foundation

@MainActor
final class NativeRuntimeAppControlRouter {
    private let ledger: NativeRuntimeStopLedger
    private let appInstanceID: String
    private let validateOwner: () throws -> Void
    private let retainedModel: () -> LibraryModel?

    init(appInstanceID: String, library: NativeRuntimeLibraryIdentity,
         validateOwner: @escaping () throws -> Void, retainedModel: @escaping () -> LibraryModel?) {
        ledger = .init(appInstanceID: appInstanceID, library: library)
        self.appInstanceID = appInstanceID
        self.validateOwner = validateOwner
        self.retainedModel = retainedModel
    }

    /// The request was decoded and checked once by the server (peer, size, library); it is trusted here.
    func handle(_ request: NativeRuntimeControlRequest, context: NativeRuntimeRequestContext) throws -> NativeRuntimeControlResponse {
        guard NativeLibraryReader.isCanonicalID(request.vmID) else { throw NativeRuntimeError.invalidMessage }
        switch request.operation {
        case .pause, .resume, .suspend:
            return try changePause(request, context: context)
        case .stop, .stopStatus:
            return try ledger.process(request, retainsTarget: { retainedModel()?.retainsOwnedStopTarget(request) ?? true }) {
                guard let model = retainedModel() else { throw NativeRuntimeStopRefused.modelUnavailable }
                return try model.requestOwnedRuntimeStop(request)
            }
        }
    }

    /// One request on the retained session's bound input channel. A stop ticket, historical exit
    /// or attachment cannot authorize it. Only the probe's later BVPAUSE record confirms the change.
    private func changePause(_ request: NativeRuntimeControlRequest,
                             context: NativeRuntimeRequestContext) throws -> NativeRuntimeControlResponse {
        func reply(_ reason: String? = nil) -> NativeRuntimeControlResponse {
            .init(schema: NativeRuntimeControlCodec.responseSchema, scope: NativeRuntimeControlCodec.scope,
                  requestID: request.requestID, library: request.library, vmID: request.vmID, appInstanceID: appInstanceID,
                  requestedOperationID: request.operationID, target: request.target,
                  disposition: reason == nil ? .requested : .refused, observation: nil,
                  refusal: reason == nil ? nil : (request.target.appInstanceID == appInstanceID ? .refused : .ownerChanged),
                  reason: reason)
        }
        guard request.target.appInstanceID == appInstanceID else { return reply(NativeRuntimeStopRefused.ownerChanged.reason) }
        guard let model = retainedModel() else { return reply(NativeRuntimeStopRefused.modelUnavailable.reason) }
        let owned = model.runtimeRecords(slug: request.vmID).map(\.session).filter { $0.ownedProcessIdentity != nil }
        guard owned.count == 1, let session = owned.first, let identity = session.ownedProcessIdentity,
              identity.token.uuidString == request.target.runToken, identity.processID == request.target.processID,
              session.lastOwnedExit?.identity != identity, session.process?.isRunning == true else {
            return reply(NativeRuntimeStopRefused.notOwned.reason)
        }
        guard session.pauseAvailable, session.ownedController?.operation == nil,
              session.ownedController?.ledger.helperRunning != false else {
            return reply("Wait until the VM is running in BridgeVM, then try again.")
        }
        // Check after the main actor hop and again at the write, under the channel lock.
        let admit = { [self] in
            try validateOwner()
            try context.validateAdmission()
            guard session.process?.isRunning == true, session.ownedProcessIdentity == identity else {
                throw NativeRuntimeStopRefused.notOwned
            }
        }
        try admit()
        let outcome = switch request.operation {
        case .pause: session.requestPause(admit: admit)
        case .suspend: session.requestSuspend(admit: admit)
        default: session.requestResume(admit: admit)
        }
        return reply(outcome.message)
    }
}
