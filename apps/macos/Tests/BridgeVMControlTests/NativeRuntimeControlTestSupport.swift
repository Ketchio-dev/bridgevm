import Foundation
@testable import BridgeVMControl

enum NativeRuntimeControlTestSupport {
    static let app = "A0000000-0000-0000-0000-000000000001"
    static let token = "B0000000-0000-0000-0000-000000000001"
    static let operationID = "C0000000-0000-0000-0000-000000000001"
    static let target = NativeRuntimeStopTarget(appInstanceID: app, runToken: token, processID: 123)

    static func observation(_ phase: NativeRuntimeStopObservation.Phase, exit: Bool = false) -> NativeRuntimeStopObservation {
        .init(operationID: operationID, phase: phase, acceptedUptime: 10, deadlineUptime: 202,
            runnerExit: exit ? .init(process: .init(token: token, processID: 123), reason: "exit", status: 1) : nil,
            failure: phase == .unconfirmed ? .cleanupFailed : nil)
    }

    /// An app for this library with `answer` behind its socket.
    static func owner(root: URL, answer: @escaping NativeRuntimeOwner.Handler) throws -> NativeRuntimeOwner {
        let owner = try NativeRuntimeOwner(library: .open(rootURL: root, create: true))
        try owner.start(handler: answer)
        return owner
    }

    /// The app's own handlers for `model` behind the socket.
    @MainActor static func owner(_ model: LibraryModel, app: String = app) throws -> NativeRuntimeOwner {
        let library = try NativeRuntimeLibraryHandle.open(rootURL: model.rootURL, create: false)
        let owner = try NativeRuntimeOwner(library: library)
        let handlers = NativeRuntimeAppHandlers(appInstanceID: app,
            validateOwner: { [weak owner] in try owner?.validateCurrentOwnership() }, library: { model })
        try owner.start { try await handlers.answer($0, expires: $1) }
        return owner
    }
}
