import Foundation

enum NativeRuntimeControlContracts {
    static func handler(control: URL, mode: String) -> NativeRuntimeRequestRouter.ControlHandler? {
        guard mode == "control" || mode == "control-slow" else { return nil }
        let state = State(control: control)
        return { request, context in
            try context.validateAdmission()
            let response = try state.respond(request)
            if mode == "control-slow", request.operation == .stop {
                // Deliberately acknowledge task cancellation late to exercise slot retention.
                let delay = Task.detached { try? await Task.sleep(nanoseconds: 5_000_000_000) }
                await delay.value
            }
            return response
        }
    }

    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private let control: URL
        private var requests: [String: NativeRuntimeControlRequest] = [:]
        init(control: URL) { self.control = control }

        func respond(_ request: NativeRuntimeControlRequest) throws -> NativeRuntimeControlResponse {
            func reply(_ disposition: NativeRuntimeControlResponse.Disposition,
                       observation: NativeRuntimeStopObservation? = nil,
                       refusal: NativeRuntimeStopRefusal? = nil) -> NativeRuntimeControlResponse {
                .init(schema: NativeRuntimeControlCodec.responseSchema, scope: NativeRuntimeControlCodec.scope,
                    requestID: request.requestID, library: request.library, vmID: request.vmID,
                    appInstanceID: request.target.appInstanceID, requestedOperationID: request.operationID,
                    target: request.target, disposition: disposition, observation: observation, refusal: refusal,
                    reason: refusal.map { "fixture refusal: \($0.rawValue)" })
            }
            if request.operation == .pause || request.operation == .resume { return reply(.requested) }

            lock.lock(); defer { lock.unlock() }
            let known = requests[request.operationID]
            if let known, known.target != request.target || known.vmID != request.vmID {
                return reply(.refused, refusal: .refused)
            }
            if known == nil, request.operation == .stopStatus { return reply(.refused, refusal: .operationUnknown) }
            if known == nil, request.operation == .stop {
                requests[request.operationID] = request
                try Data().write(to: control.appendingPathComponent("admitted-" + request.operationID), options: .withoutOverwriting)
            }
            let observation = NativeRuntimeStopObservation(operationID: request.operationID, phase: .guestGrace,
                acceptedUptime: 10, deadlineUptime: 202, supervisorComplete: nil, runnerExit: nil, failure: nil)
            return reply(request.operation == .stopStatus ? .status : known == nil ? .accepted : .existing,
                         observation: observation)
        }
    }
}
