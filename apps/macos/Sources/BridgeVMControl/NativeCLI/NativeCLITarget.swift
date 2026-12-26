import Foundation

/// The library and VM a runtime command names, and the app that owns that library.
struct NativeCLITarget {
    let id: String
    let library: NativeRuntimeLibraryHandle
    let saved: NativeRuntimeSavedConfiguration
    let config: VMConfig?

    init(rootURL: URL, id: String) throws {
        self.id = id
        library = try NativeRuntimeLibraryHandle.open(rootURL: rootURL, create: false)
        (saved, config) = NativeCLIStatusConfiguration.readWithConfig(library: library, id: id)
    }

    func status() throws -> NativeRuntimeResponse {
        try NativeRuntimeClient.query(library: library, .status(vmID: id, savedDigest: saved.digest))
    }

    static func reason(_ error: Error) -> String {
        (error as? NativeRuntimeError)?.rawValue ?? NativeRuntimeError.transportFailure.rawValue
    }
}
