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

    /// One launch choice for the Dock, library and command palette. Recheck the run a menu showed.
    struct PinnedAppMenu {
        let apps: [HvfGuestStartApp]
        let primary: String
        let choose: (HvfGuestStartApp, () -> Void) -> Void

        var running: Bool { primary == "Open Display" }
    }

    func pinnedAppMenu(for vm: VMConfig, matching search: String = "") -> PinnedAppMenu? {
        let apps = savedWindowsApps(for: vm).filter {
            search.isEmpty || "Open \($0.name)".localizedStandardContains(search)
        }
        guard !apps.isEmpty, let primary = primaryRuntimeAction(for: vm) else { return nil }
        let running = primary == "Open Display"
        let session = running ? hvfRuntimeSessions.existingSession(for: vm) : nil
        let boot = session?.guestBoot
        if running, HvfGuestStartApps.unavailableReason(session) != nil { return nil }
        return PinnedAppMenu(apps: apps, primary: primary) { [weak self, weak session] app, dismiss in
            guard let self, !ControlDisplayClose.quitting, self.vms.contains(vm),
                  self.primaryRuntimeAction(for: vm) == primary,
                  self.savedWindowsApps(for: vm).contains(app) else { return }
            if running {
                guard let session, self.hvfRuntimeSessions.owns(session, for: vm), session.guestBoot == boot,
                      session.catchUpForAppLaunch(), HvfGuestStartApps.unavailableReason(session) == nil else { return }
                dismiss()
                // Presenting the desktop would end App Windows.
                let display = session.appWindows != nil
                    ? HvfDisplayWindowController.openStates.first { $0.session === session }
                    : HvfDisplayWindowController.present(session: session, title: session.displayTitle)
                display?.startApps.openAfterStart(app)
            } else {
                dismiss()
                Task {
                    guard self.vms.contains(vm), self.primaryRuntimeAction(for: vm) == primary else { return }
                    await self.openPinnedApp(app, in: vm)
                }
            }
        }
    }

    /// The app may have been uninstalled and no longer have a button in All Apps.
    func unpinWindowsApp(_ app: HvfGuestStartApp, for config: VMConfig,
                         displays: [HvfDisplayWindowState]? = nil) {
        let key = HvfGuestStartApps.pinsKey(root: rootURL, slug: config.slug)
        var pins = HvfGuestStartApps.pins(in: pinDefaults, key: key)
        pins.removeValue(forKey: app.appID.lowercased())
        HvfGuestStartApps.savePins(pins, in: pinDefaults, key: key)
        // Otherwise the next pin in the running VM writes this one back too.
        if let session = hvfRuntimeSessions.existingSession(for: config) {
            let windows = displays ?? HvfDisplayWindowController.openStates
            windows.first { $0.session === session }?.startApps.loadPins()
        }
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
