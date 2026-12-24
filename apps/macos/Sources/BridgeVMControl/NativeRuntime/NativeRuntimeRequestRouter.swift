import Foundation

struct NativeRuntimeRequestRouter: Sendable {
    typealias ControlHandler = @Sendable (NativeRuntimeControlRequest, NativeRuntimeRequestContext) async throws -> NativeRuntimeControlResponse
    typealias StartHandler = @Sendable (NativeRuntimeStartRequest, NativeRuntimeRequestContext) async throws -> NativeRuntimeStartResponse
    typealias InstallHandler = @Sendable (NativeInstallControlRequest, NativeRuntimeRequestContext) async throws -> NativeInstallControlResponse
    typealias SettingsHandler = @Sendable (NativeRuntimeSettingsRequest, NativeRuntimeRequestContext) async throws -> NativeRuntimeSettingsResponse
    let settings: SettingsHandler?
    let library: NativeRuntimeLibraryIdentity
    let status: NativeRuntimeServer.Handler
    let control: ControlHandler?; let start: StartHandler?; let install: InstallHandler?

    init(library: NativeRuntimeLibraryIdentity, status: @escaping NativeRuntimeServer.Handler,
         control: ControlHandler? = nil, start: StartHandler? = nil, install: InstallHandler? = nil,
         settings: SettingsHandler? = nil) {
        self.settings = settings
        self.library = library; self.status = status; self.control = control; self.start = start; self.install = install
    }
}

extension NativeRuntimeRequestRouter {
    private struct Envelope: Decodable {
        let schema: String
        let library: NativeRuntimeLibraryIdentity
        let vmID: String
    }

    /// The one check of a request (size, library, VM ID); handlers trust it afterwards. Dispatches on the
    /// explicit `schema` field, so tolerant decoding cannot route a request to another handler.
    func reply(to bytes: Data, context: NativeRuntimeRequestContext) async throws -> Data {
        try context.validateAdmission()
        func answer<Call: NativeRuntimeCall>(_ handler: ((Call, NativeRuntimeRequestContext) async throws -> Call.Reply)?)
            async throws -> Data {
            guard let handler else { throw NativeRuntimeError.invalidMessage }
            let request = try NativeRuntimeCodec.decode(Call.self, from: bytes, limit: NativeRuntimeCodec.maximumRequestBytes)
            return try NativeRuntimeCodec.encode(try await handler(request, context))
        }
        let envelope = try NativeRuntimeCodec.decode(Envelope.self, from: bytes, limit: NativeRuntimeCodec.maximumRequestBytes)
        guard envelope.library == library else { throw NativeRuntimeError.libraryChanged }
        // The VM ID names a folder in the library.
        guard !envelope.vmID.isEmpty, !envelope.vmID.contains("/"), envelope.vmID != ".", envelope.vmID != ".." else {
            throw NativeRuntimeError.invalidMessage
        }
        switch envelope.schema {
        case NativeRuntimeCodec.requestSchema:
            return try await answer { (request: NativeRuntimeRequest, _) in try await status(request) }
        case NativeRuntimeControlCodec.requestSchema: return try await answer(control)
        case NativeRuntimeStartCodec.requestSchema: return try await answer(start)
        case NativeInstallControlCodec.requestSchema: return try await answer(install)
        case NativeRuntimeSettingsRequest.requestSchema: return try await answer(settings)
        default: throw NativeRuntimeError.invalidMessage
        }
    }
}
