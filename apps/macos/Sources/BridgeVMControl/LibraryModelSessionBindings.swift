import Foundation

extension LibraryModel {
    func shouldShowWindowsInstall(for config: VMConfig) -> Bool {
        if windowsInstallSessions.isActive(slug: config.slug) { return true }
        if hvfRuntimeSessions.isActive(slug: config.slug) { return false }
        return config.engineKind == .hvfEngine && config.installPending == true
    }

    func hvfRuntimeSession(for config: VMConfig) -> HvfEngineSession? {
        let latest = latestConfiguration(for: config)
        guard let session = hvfRuntimeSessions.session(for: latest, libraryRoot: rootURL, e2eHostDiagnosticStopAdmitted: e2eHostDiagnosticStopAdmitted) else { return nil }
        bindRuntimeSession(session, configuration: latest)
        return session
    }

    func hvfRuntimeDetailSession(for config: VMConfig) -> HvfEngineSession? {
        guard hasHvfRuntimeDetail(config) else { return nil }
        return hvfRuntimeSession(for: config)
    }

    /// Whether `hvfRuntimeDetailSession` would return a session, without creating one.
    func hasHvfRuntimeDetail(_ config: VMConfig) -> Bool {
        hvfRuntimeSessions.isActive(slug: config.slug)
            || (config.engineKind == .hvfEngine && config.installPending != true)
    }

    func experimentalHvfRuntimeSession() -> HvfEngineSession {
        hvfRuntimeSessions.experimentalSession()
    }
}
