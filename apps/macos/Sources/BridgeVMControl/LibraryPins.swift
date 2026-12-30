import Foundation

extension LibraryModel {
    // A workspace preference, not part of vm.json or the inventory used at startup.
    private var pinsKey: String { "pinnedVMs " + rootURL.standardizedFileURL.path }

    var pinnedSlugs: Set<String> {
        Set(pinDefaults.stringArray(forKey: pinsKey) ?? [])
    }

    func setPinned(_ pinned: Bool, for config: VMConfig) {
        var slugs = pinnedSlugs
        guard pinned != slugs.contains(config.slug) else { return }
        if pinned { slugs.insert(config.slug) } else { slugs.remove(config.slug) }
        if slugs.isEmpty { pinDefaults.removeObject(forKey: pinsKey) }
        else { pinDefaults.set(Array(slugs), forKey: pinsKey) }
        objectWillChange.send()
    }

    func pinnedWindowsApps(for config: VMConfig) -> [HvfGuestStartApp] {
        guard !hvfRuntimeSessions.isActive(slug: config.slug), cachedControlModels[config.slug]?.running != true else { return [] }
        return savedWindowsApps(for: config)
    }

    func savedWindowsApps(for config: VMConfig) -> [HvfGuestStartApp] {
        guard config.engineKind == .hvfEngine, !config.isLinux, !shouldShowWindowsInstall(for: config) else { return [] }
        let key = HvfGuestStartApps.pinsKey(root: rootURL, slug: config.slug)
        return HvfGuestStartApps.sorted(HvfGuestStartApps.pins(in: pinDefaults, key: key).compactMap { id, name in
            name.isEmpty ? nil : HvfGuestStartApp(name: name, appID: id)
        })
    }

    /// The app may have been uninstalled and no longer have a button in All Apps.
    func unpinWindowsApp(_ app: HvfGuestStartApp, for config: VMConfig) {
        let key = HvfGuestStartApps.pinsKey(root: rootURL, slug: config.slug)
        var pins = HvfGuestStartApps.pins(in: pinDefaults, key: key)
        pins.removeValue(forKey: app.appID.lowercased())
        HvfGuestStartApps.savePins(pins, in: pinDefaults, key: key)
        objectWillChange.send()
    }

    func openPinnedApp(_ app: HvfGuestStartApp, in config: VMConfig,
                       show: @MainActor (HvfEngineSession) -> HvfDisplayWindowState? = { session in
                           HvfDisplayWindowController.present(session: session, title: session.displayTitle)
                       }) async {
        guard pinnedWindowsApps(for: config).contains(app) else { return }
        weak var display: HvfDisplayWindowState?
        guard let session = await startWindowsToOpen(config, present: { display = show($0) },
            tell: { self.operationError = $0 }), let display, display.session === session else { return }
        display.startApps.openAfterStart(app)
    }
}
