import Foundation

/// The library and VM a runtime command names, and the app that owns that library.
struct NativeCLITarget {
    let rootURL: URL
    let id: String
    let library: NativeRuntimeLibraryHandle
    let saved: NativeRuntimeSavedConfiguration

    init(rootURL: URL, id: String) throws {
        self.rootURL = rootURL; self.id = id
        library = try NativeRuntimeLibraryHandle.open(rootURL: rootURL, create: false)
        saved = NativeCLIStatusConfiguration.read(library: library, id: id)
    }

    func status() throws -> NativeRuntimeResponse {
        try NativeRuntimeClient.query(rootURL: rootURL, request: NativeRuntimeRequest(
            schema: NativeRuntimeCodec.requestSchema, operation: "status", requestID: UUID().uuidString,
            library: library.identity, vmID: id, savedConfiguration: saved))
    }

    static func reason(_ error: Error) -> String {
        (error as? NativeRuntimeError)?.rawValue ?? NativeRuntimeError.transportFailure.rawValue
    }
}
