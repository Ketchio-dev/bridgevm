import Foundation

extension NativeRuntimeStopObservation {
    init(_ value: HvfOwnedStopObservation) {
        self.operationID = value.operationID.uuidString
        phase = value.phase
        acceptedUptime = value.acceptedUptime
        deadlineUptime = value.deadlineUptime
        runnerExit = value.runnerExit.map { exit in
            let reason: String
            switch exit.reason {
            case .exit: reason = "exit"
            case .uncaughtSignal: reason = "uncaughtSignal"
            case .unknown: reason = "unknown"
            }
            return .init(process: .init(token: exit.identity.token.uuidString, processID: exit.identity.processID),
                         reason: reason, status: exit.status)
        }
        failure = value.failure
    }
}
