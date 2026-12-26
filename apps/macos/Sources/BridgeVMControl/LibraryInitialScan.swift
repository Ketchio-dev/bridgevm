import Foundation

enum LibraryInitialScan {
    static func perform(rootURL: URL, migrateLegacy: Bool) -> VMLibraryScan {
        if migrateLegacy {
            VMLibrary.migrateLegacyIfNeeded(rootURL: rootURL, legacy: VMConfig.loadLegacy())
        }
        // BridgeVM 0.1 kept a setup disk of about 8 GB here for every Windows ISO.
        try? FileManager.default.removeItem(at: rootURL.appendingPathComponent("Derived/WindowsInstallSources"))
        return VMLibrary.scan(rootURL: rootURL, recoverMoves: true)
    }
}
