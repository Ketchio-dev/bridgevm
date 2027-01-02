#if canImport(AppKit)
import AppKit
@MainActor
final class ControlAppDelegate: NSObject, NSApplicationDelegate {
    private lazy var termination = ControlAppTermination(
        sessions: { NativeRuntimeAppOwner.terminationSessions }, presenter: .alerts,
        reply: {
            ControlDisplayClose.quitting = $0
            NSApp.reply(toApplicationShouldTerminate: $0)
        }, preparationLibrary: { NativeRuntimeAppOwner.retainedLibrary },
        retryQuit: { NSApp.terminate(nil) })

    static func activate() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// macOS keeps a held letter's repeats for its accent menu, so Windows got one letter. AppKit has no public way to turn
    /// that off for one view, so BridgeVM's own text fields lose the menu too. A user's own setting still wins.
    func applicationWillFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.register(defaults: ["ApplePressAndHoldEnabled": false])
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.activate()
        HvfDriveDisconnect.watch { NativeRuntimeAppOwner.sessions }
        HvfAppWindowsController.makeFactory = { HvfAppWindowsFactory(session: $0) }
    }
    /// Cmd+Q, the Dock, a Mac logout/restart/shutdown and the last window all ask here first.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        shouldTerminate(reason: .current())
    }

    func shouldTerminate(reason: ControlAppTermination.QuitReason) -> NSApplication.TerminateReply {
        // A logout goes on past an edit that can't be saved, so only the user's own Quit shows it.
        let saved = HvfVMSettingsDraft.saveOpenSheets(revealingProblem: reason == .user)
        guard saved || reason != .user else { return .terminateCancel }
        ControlDisplayClose.quitting = true
        let result = termination.shouldTerminate(reason: reason)
        if result == .terminateCancel { ControlDisplayClose.quitting = false }
        return result
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let sessions = NativeRuntimeAppOwner.sessions
        let plan = ControlAppReopenPlan.make(hasVisibleWindows: flag,
            runningVMs: sessions.map { $0.hasActiveRuntimeWork },
            visibleDisplays: sessions.map { HvfDisplayWindowController.hasVisibleDisplay(for: $0) },
            appWindows: sessions.map { $0.appWindows != nil && !$0.pause.holdsInput }, // paused: Resume first
            front: HvfAppMacNSWindow.frontSession().flatMap { front in sessions.firstIndex { $0 === front } })
        if let index = plan.startMenuIndex {
            _ = sessions[index].sendToolbarKey("win")
            return false // AppKit would restore a minimized app window too
        }
        if plan.showLibrary { ControlLibraryWindow.show() }
        for index in plan.displayIndices {
            let session = sessions[index]
            HvfDisplayWindowController.present(session: session, title: session.displayTitle)
        }
        return true
    }
    /// VM windows, pinned VMs and pinned Windows apps.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        HvfDockMenu.make(displays: HvfDisplayWindowController.openStates, library: NativeRuntimeAppOwner.retainedLibrary)
    }
    /// Finder's Open With > BridgeVM and files dropped on the Dock icon (CFBundleDocumentTypes,
    /// rank Alternate): copied to the running Windows and opened there (HvfOpenFiles).
    func application(_ application: NSApplication, open urls: [URL]) {
        let front = HvfDisplayWindowController.sessionsFrontToBack(application.orderedWindows)
        HvfOpenFilesAtLaunch.receive(urls, frontToBack: front) { [weak self] files, order in
            self?.openFiles(files, frontToBack: order)
        }
    }
    private func openFiles(_ urls: [URL], frontToBack: [HvfEngineSession]) {
        HvfOpenFiles.open(urls, sessions: NativeRuntimeAppOwner.sessions, frontToBack: frontToBack,
            library: NativeRuntimeAppOwner.retainedLibrary,
            present: { session in
                // In App Windows the opened file gets a Mac window of its own.
                guard session.appWindows == nil else { return }
                HvfDisplayWindowController.present(session: session, title: session.displayTitle)
            },
            tell: { text in
                // After the open event, so a launch by Open With shows it over the library window.
                DispatchQueue.main.async {
                    let alert = NSAlert()
                    alert.messageText = text
                    alert.runModal()
                }
            })
    }
    /// Runs only after every stop above has completed: releases the library owner lock.
    func applicationWillTerminate(_ notification: Notification) {
        ControlAppPower.shared.shutdown()
        NativeRuntimeAppOwner.shutdown()
    }
}
#endif
