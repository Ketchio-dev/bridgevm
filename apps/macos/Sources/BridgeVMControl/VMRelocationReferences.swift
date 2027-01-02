import Foundation

enum VMRelocationReferences {
    static func permits(_ config: VMConfig, rootURL: URL) -> Bool {
        config.engineKind == .hvfEngine && refusal(for: config, rootURL: rootURL) == nil
    }

    static func refusal(for config: VMConfig, rootURL: URL) -> String? {
        do {
            try LibrarySavedReferences.validate(config, rootURL: rootURL,
                affectedPath: URL(fileURLWithPath: config.bundlePath))
            return nil
        } catch {
            return "Another VM in your library may be using files in this VM’s folder. Move or delete that VM first, then try again."
        }
    }

    static func failureMessage(for config: VMConfig, rootURL: URL, original: NativeRuntimeFileIdentity? = nil) -> String {
        if !VMRelocationJournal.isPending(config, rootURL: rootURL), VMLibrary.isCurrentRegistration(config, rootURL: rootURL) {
            if let message = LibraryModel.missingBundleRefusal(config) ?? refusal(for: config, rootURL: rootURL) { return message }
            if let original, NativeRuntimeFileIdentity(directoryAt: config.bundlePath) == original {
                return "The VM is still in its original folder. Check that you can write to the destination, or choose another folder and try again."
            }
        }
        return "BridgeVM couldn’t confirm that the move finished. Check the VM’s original folder and the folder you chose in Finder."
    }
}
