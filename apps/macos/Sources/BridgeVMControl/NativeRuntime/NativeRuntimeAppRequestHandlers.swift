import Foundation

@MainActor
final class NativeRuntimeAppRequestHandlers {
    private let resources: NativeRuntimeRequestRouter.ResourcesHandler
    private let control: NativeRuntimeAppControlRouter; private let start: NativeRuntimeAppStartRouter; private let install: NativeRuntimeAppInstallRouter

    init(appInstanceID: String, library: NativeRuntimeLibraryIdentity,
         validateOwner: @escaping () throws -> Void, retainedModel: @escaping () -> LibraryModel?) {
        resources = { @MainActor request, context in
            try context.validateAdmission()
            try validateOwner()
            guard NativeLibraryReader.isCanonicalID(request.vmID) else { throw NativeRuntimeError.invalidMessage }
            let outcome: NativeRuntimeResourcesResponse.Outcome
            if request.appInstanceID != appInstanceID { outcome = .ownerChanged }
            else if let model = retainedModel() {
                outcome = model.setResources(request, context: context, validateOwner: validateOwner)
            } else { outcome = .modelUnavailable }
            return .init(schema: NativeRuntimeResourcesResponse.schemaID, requestID: request.requestID,
                         appInstanceID: appInstanceID, vmID: request.vmID, outcome: outcome)
        }
        control = .init(appInstanceID: appInstanceID, library: library, validateOwner: validateOwner, retainedModel: retainedModel)
        start = .init(appInstanceID: appInstanceID, library: library, retainedModel: retainedModel)
        install = .init(appInstanceID: appInstanceID, library: library, validateOwner: validateOwner, retainedModel: retainedModel)
    }

    func serve(owner: NativeRuntimeOwner, status: @escaping NativeRuntimeServer.Handler) throws {
        try owner.start(controlHandler: { [control] request, context in
            try await control.handle(request, context: context)
        }, startHandler: { [start] request, _ in
            try await start.handle(request)
        }, installHandler: { [install] request, _ in
            try await install.handle(request)
        }, resourcesHandler: resources, handler: status)
    }
}
