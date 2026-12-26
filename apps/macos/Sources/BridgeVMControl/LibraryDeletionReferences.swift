import Foundation

/// All product deletion paths remove an entire library entry, which can also
/// contain a different saved VM's relocated bundle or installation inputs.
/// Check immediately before removal; this is not a concurrent-writer lock.
enum LibraryDeletionReferences {
    static func delete(_ config: VMConfig, rootURL: URL) -> Bool {
        guard refusal(for: config, rootURL: rootURL) == nil,
              VMLibrary.delete(config.slug, rootURL: rootURL) else { return false }
        #if canImport(AppKit)
        HvfDisplayWindowPlacement.forget(slug: config.slug)
        #endif
        return true
    }

    static func refusal(for config: VMConfig, rootURL: URL) -> String? {
        do {
            try HvfPendingDeletionReferences.validate(config, rootURL: rootURL)
            // The media lease does not cover changes to the selected VM’s registration.
            guard VMLibrary.isCurrentRegistration(config, rootURL: rootURL) else {
                return "The VM’s settings changed. Refresh the library and check the VM before deleting it."
            }
            return nil
        } catch {
            return "Another VM in your library may be using files in this VM’s folder. Move or delete that VM first, then try again."
        }
    }

    static func failureMessage(for config: VMConfig, rootURL: URL) -> String {
        refusal(for: config, rootURL: rootURL)
            ?? "The library entry for \(config.name) could not be removed from disk."
    }
}
