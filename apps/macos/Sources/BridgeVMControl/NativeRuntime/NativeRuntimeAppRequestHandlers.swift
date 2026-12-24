import Foundation

@MainActor
final class NativeRuntimeAppRequestHandlers {
    private let settings: NativeRuntimeRequestRouter.SettingsHandler
    private let control: NativeRuntimeAppControlRouter; private let start: NativeRuntimeAppStartRouter; private let install: NativeRuntimeAppInstallRouter

    init(appInstanceID: String, library: NativeRuntimeLibraryIdentity,
         validateOwner: @escaping () throws -> Void, retainedModel: @escaping () -> LibraryModel?) {
        settings = { @MainActor request, context in
            try context.validateAdmission()
            try validateOwner()
            guard request.appInstanceID == appInstanceID else { return .init(outcome: .ownerChanged) }
            return .init(outcome: retainedModel()?.setPreference(request) ?? .modelUnavailable)
        }
        control = .init(appInstanceID: appInstanceID, library: library, validateOwner: validateOwner, retainedModel: retainedModel)
        start = .init(appInstanceID: appInstanceID, library: library, retainedModel: retainedModel)
        install = .init(appInstanceID: appInstanceID, library: library, validateOwner: validateOwner, retainedModel: retainedModel)
    }

    func serve(owner: NativeRuntimeOwner, status: @escaping NativeRuntimeServer.Handler) throws {
        try owner.start(controlHandler: { [control] request, context in
            try await control.handle(request, context: context)
        }, startHandler: { [start] request, _ in
            await start.handle(request)
        }, installHandler: { [install] request, _ in
            try await install.handle(request)
        }, settingsHandler: settings, handler: status)
    }
}
