#if canImport(AppKit)
import AppKit
import Combine
import SwiftUI

/// One VM display window (HvfDisplayWindowController): its session, its Guest windows sheet, and its Windows apps
/// (the Virtual Machine > Windows Apps submenu and its All Apps… sheet).
@MainActor
final class HvfDisplayWindowState: ObservableObject {
    let session: HvfEngineSession
    let startApps: HvfGuestStartAppsController
    weak var window: NSWindow?
    @Published var showsWindowInventory = false
    @Published var showsAllApps = false
    @Published var showsSettings = false
    /// In App Windows the VM window, which the sheets above belong to, is hidden: they open in this window instead.
    private(set) var detachedSheet: NSWindow?
    private var sheetEnd: AnyCancellable?

    init(session: HvfEngineSession, pinDefaults: UserDefaults = .standard) {
        self.session = session
        startApps = HvfGuestStartAppsController(session: session, pinDefaults: pinDefaults)
        startApps.onNotice = { [weak self] in self?.tell($0) }
    }
}

/// The VM display window that is the main window, which the menu bar's Virtual Machine menu acts on;
/// none while the library window is in front.
@MainActor
final class HvfVirtualMachineMenuTarget: ObservableObject {
    static let shared = HvfVirtualMachineMenuTarget()
    @Published private(set) var display: HvfDisplayWindowState?
    private var menuBarTracking: NSObjectProtocol?

    /// The menu bar opening asks the guest for its apps again when the list is stale, so Windows Apps is current
    /// (NSMenu.didBeginTrackingNotification's object is the main menu for the menu bar).
    init() {
        menuBarTracking = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification,
                                                                 object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let menu = note.object as? NSMenu, menu === NSApp?.mainMenu else { return }
                self.menuBarOpened()
            }
        }
    }

    deinit { if let menuBarTracking { NotificationCenter.default.removeObserver(menuBarTracking) } }

    /// The menu takes the key-ups while it is open, so keys held down on the guest go up first.
    func menuBarOpened() {
        display?.session.releaseHeldKeys()
        guard let display, display.startApps.unavailableReason == nil else { return }
        display.startApps.loadIfStale()
    }

    func became(_ display: HvfDisplayWindowState) { if self.display !== display { self.display = display } }
    func resigned(_ display: HvfDisplayWindowState) { if self.display === display { self.display = nil } }
}

/// Which items the session in front takes now, by the rules of the dashboard's own controls; all
/// off without a VM window in front.
struct HvfVirtualMachineMenuState: Equatable {
    var sendsKeys = false
    var savesScreen = false
    var takesSnapshot = false
    var copiesFiles = false
    var copiesFromWindows = false
    var sharesFolder = false
    var opensWindowsShare = false
    var pauses = false
    var paused = false
    var canMute = false
    var muted = false
    var suspends = false
    var takesDisc = false
    var hasDisc = false
    var restarts = false
    var stops = false
    var discardChanges = false
    var listsWindows = false
    /// Why Windows Apps lists no app, in one plain sentence; nil when the guest takes STARTAPPS now.
    var windowsAppsUnavailable: String? = HvfGuestStartApps.notRunning
    var appWindowsOn = false
    var appWindowsAvailable = false // Leave always; Enter while Windows runs with Guest Tools connected
    var linux = false // hides what only Windows with Guest Tools takes
    var secondDisplay = false // the VM has one (HvfSecondDisplay)
    var secondDisplayAvailable = false
    var taskbarShown = false // App Windows shows Windows' taskbar (offered while App Windows is on)
}

extension HvfVirtualMachineMenuState {
    @MainActor init(session: HvfEngineSession?) {
        self.init()
        guard let session else { return }
        linux = session.isLinuxGuest
        discardChanges = session.config.rollback
        let running = session.vmmControlAvailable && !session.runtimeStartupWorkerPending
        sendsKeys = running && !session.pause.holdsInput && !session.controlAltDeleteWouldOnlyWake
        copiesFiles = session.canCopyFilesFromMac || session.copyFilesRefusal != nil // choosing it says why
        copiesFromWindows = session.canCopyFromWindows
        sharesFolder = session.sharedFolderPath != nil
        opensWindowsShare = session.canOpenWindowsShare
        paused = session.pause.showsResume
        canMute = session.canMuteSound
        muted = session.audioNotice.muted
        pauses = session.pauseToggleAvailable
        suspends = session.suspendAvailable
        takesDisc = session.discAvailable
        hasDisc = takesDisc && session.disc != nil
        restarts = session.pauseAvailable // HvfRestartControl
        // The dashboard's Shut Down, as a quit asks it: this app's own run, with no stop under way.
        stops = session.mayHaveOwnedWork && session.terminationStopAvailable && !session.runtimeStartupWorkerPending
            && session.pause != .suspending
        if case .connected = session.connectionState { listsWindows = !session.pause.holdsInput }
        windowsAppsUnavailable = HvfGuestStartApps.unavailableReason(session)
        secondDisplay = session.config.usesSecondDisplay
        secondDisplayAvailable = session.secondDisplay.drawn && session.appWindows == nil
        appWindowsOn = session.appWindows != nil || session.appWindowsPending != nil
        takesSnapshot = session.quickSnapshotAvailable
        savesScreen = !appWindowsOn && !session.config.virtioGpu3d && session.canSaveScreen
        appWindowsAvailable = appWindowsOn
            || (HvfAppWindowsController.makeFactory != nil && HvfAppWindowsController.canEnter(session))
        taskbarShown = (session.appWindows ?? session.appWindowsPending)?.showsTaskbar ?? false
    }
}

enum HvfDisplaySheet { case settings, windows, allApps }

/// Closes a VM window sheet shown in a window of its own (HvfDisplayWindowState.show); nil in a real sheet.
private struct HvfCloseSheetKey: EnvironmentKey {
    static let defaultValue: (@MainActor () -> Void)? = nil
}

extension EnvironmentValues {
    var hvfCloseSheet: (@MainActor () -> Void)? {
        get { self[HvfCloseSheetKey.self] }
        set { self[HvfCloseSheetKey.self] = newValue }
    }
}

enum HvfVirtualMachineMenuAction {
    case ctrlAltDelete, screenCapture, saveScreenshot, pause, suspend, insertDisc, ejectDisc, restart, stop, windows, appWindows, taskbar, secondDisplay
    case startApp(HvfGuestStartApp), allApps, refreshApps
    case sendKey(String), takeSnapshot, copyFiles, copyFromWindows
    case showSharedFolder, openWindowsShare
    case mute(Bool)
}

extension HvfDisplayWindowState {
    func perform(_ action: HvfVirtualMachineMenuAction) {
        switch action {
        case .sendKey(let key):
            guard HvfVirtualMachineMenuState(session: session).sendsKeys else { return }
            if !session.sendToolbarKey(key) { tell("Couldn’t send the key to the VM. Try again in a moment.") }
        case .ctrlAltDelete:
            guard !session.controlAltDeleteWouldOnlyWake else { return }
            if !session.sendToolbarKey("ctrl+alt+delete") { tell(session.guestText("Couldn’t send Ctrl+Alt+Delete to Windows. Try again in a moment.")) }
        case .saveScreenshot:
            saveScreenshot()
        case .takeSnapshot:
            session.takeQuickSnapshot()
        case .copyFiles:
            chooseFilesToCopy()
        case .copyFromWindows:
            askForWindowsFile()
        case .showSharedFolder:
            if let path = session.sharedFolderPath { tell(session.revealSharedFolder(at: path)) }
        case .openWindowsShare:
            guard session.catchUpForAppLaunch(), session.canOpenWindowsShare else { return }
            if !startApps.openSharedFolder() { tell(HvfGuestStartApps.notSent) }
        case .screenCapture:
            // Windows+Shift+S opens the Snipping Tool's capture bar, whatever the Command key setting.
            if !session.sendToolbarKey("win+shift+s") { tell("Couldn’t send Windows+Shift+S to open Snipping Tool. Try again in a moment.") }
        case .mute(let muted):
            session.setSoundMuted(muted)
        case .pause:
            guard session.pauseToggleAvailable else { return }
            tell(session.togglePause().message)
        case .suspend:
            tell(session.requestSuspend().message)
        case .insertDisc:
            tell(session.chooseDisc())
        case .ejectDisc:
            tell(session.ejectDisc())
        case .secondDisplay:
            session.secondDisplay.show()
        case .restart:
            session.restartFromMenu(tell: tell, present: present)
        case .stop:
            session.requestTerminationStop()
        case .windows:
            show(.windows)
        case .appWindows:
            toggleAppWindows()
        case .taskbar:
            toggleTaskbar()
        case let .startApp(app):
            guard session.catchUpForAppLaunch(), startApps.apps.contains(app) else { return }
            if !startApps.launch(app) { tell(HvfGuestStartApps.notSent) }
        case .allApps:
            show(.allApps)
        case .refreshApps:
            startApps.refresh()
        }
    }

    /// One of the VM window's sheets; in App Windows, where that window is hidden, in a window of its own, one at a time
    /// as sheets are.
    func show(_ sheet: HvfDisplaySheet) {
        if let detachedSheet { detachedSheet.makeKeyAndOrderFront(nil); return }
        guard session.appWindows != nil else {
            switch sheet {
            case .settings: showsSettings = true
            case .windows: showsWindowInventory = true
            case .allApps: showsAllApps = true
            }
            return
        }
        let content: AnyView, title: String
        switch sheet {
        case .settings:
            content = AnyView(HvfVMSettingsSheet(session: session)); title = "Settings"
        case .windows:
            content = AnyView(HvfWindowInventoryPanel(session: session)); title = "Open Windows"
        case .allApps:
            content = AnyView(HvfGuestStartAppsPanel(apps: startApps) { [weak self] in self?.perform(.startApp($0)) })
            title = "Windows Apps"
        }
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.title = title
        window.contentViewController = NSHostingController(rootView: content.environment(\.hvfCloseSheet) {
            [weak self] in self?.closeDetachedSheet()
        })
        window.center()
        detachedSheet = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// Its Done or Close: the views go first, so Settings ends its draft as a closed sheet does.
    func closeDetachedSheet() {
        guard let window = detachedSheet else { return }
        detachedSheet = nil
        window.contentViewController = nil
        window.close()
    }

    /// App Windows hides the VM window. A sheet open on it closes (Settings saves as its Done does) and opens again in a
    /// window of its own. The VM window hides once the sheet has gone, then `hid`: hidden before, the sheet's views
    /// could stay and Settings keep its draft, refusing Start.
    func hideForAppWindows(then hid: @escaping @MainActor () -> Void = {}) {
        // The Dock menu lists Windows' apps (HvfDockMenu) and cannot fill in once open: ask for them now.
        if startApps.unavailableReason == nil { startApps.loadIfStale() }
        let open: HvfDisplaySheet? = showsSettings ? .settings : showsWindowInventory ? .windows : showsAllApps ? .allApps : nil
        guard let open else { window?.orderOut(nil); return hid() }
        showsSettings = false
        showsWindowInventory = false
        showsAllApps = false
        let hide: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            sheetEnd = nil
            if session.appWindows != nil { window?.orderOut(nil) }
            show(open) // a sheet again if App Windows already ended
            hid()
        }
        // SwiftUI closes the sheet when it next draws, which can be later than the next turn.
        guard let window, window.attachedSheet != nil else { return DispatchQueue.main.async(execute: hide) }
        sheetEnd = NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification, object: window)
            .receive(on: DispatchQueue.main).sink { _ in MainActor.assumeIsolated(hide) }
    }

    func tell(_ message: String?) {
        guard let message else { return }
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "OK")
        present(alert) { _ in }
    }

    func present(_ alert: NSAlert, then: @escaping @MainActor (NSApplication.ModalResponse) -> Void) {
        guard let window, window.isVisible else { then(alert.runModal()); return }
        alert.beginSheetModal(for: window) { response in MainActor.assumeIsolated { then(response) } }
    }
}

/// The Virtual Machine menu while the library is in front: the selected VM's Start or Open Display, Shut Down, and the
/// actions of its "…" menu, which without this needed a mouse or macOS's Keyboard navigation setting.
struct LibraryVirtualMachineMenuItems: View {
    @ObservedObject var library: LibraryModel
    let config: VMConfig
    let presentation: Binding<LibraryWindowPresentation>

    /// Nil while the library shows no VM or has a sheet open.
    init?(library: LibraryModel, presentation: Binding<LibraryWindowPresentation>) {
        guard !presentation.wrappedValue.sheetOpen, !presentation.wrappedValue.previewingAnotherVM(library.selectedID),
              let config = library.vms.first(where: { $0.slug == library.selectedID }) else { return nil }
        self.library = library; self.config = config; self.presentation = presentation
    }

    /// The compact VM list has no dashboard to supply the Settings shortcut.
    var canShowSettings: Bool {
        let state = presentation.wrappedValue
        return !state.sheetOpen && !state.previewingAnotherVM(library.selectedID)
            && library.selectedID == config.slug && library.vms.contains(config)
            && !library.shouldShowWindowsInstall(for: config) && library.hasHvfRuntimeDetail(config)
    }

    func requestSettings() {
        guard canShowSettings else { return }
        presentation.wrappedValue.settingsRequest = .init(slug: config.slug)
    }

    var body: some View {
        ForEach(library.selectedPaletteCommands(dismiss: {})) { command in
            Button(command.title, action: command.action)
                .keyboardShortcut(command.id.hasPrefix("run.") ? KeyboardShortcut("r", modifiers: .command) : nil)
        }
        LibraryVMContextMenu(library: library, config: config,
                             running: library.cachedControlModels[config.slug]?.running == true, menuBar: presentation)
    }
}

private struct LibraryVMMenuKey: FocusedValueKey { typealias Value = LibraryVirtualMachineMenuItems }
extension FocusedValues {
    var libraryVMMenu: LibraryVirtualMachineMenuItems? {
        get { self[LibraryVMMenuKey.self] }
        set { self[LibraryVMMenuKey.self] = newValue }
    }
}

/// The menu bar's Virtual Machine menu. Cmd+, opens this VM's settings.
struct HvfVirtualMachineCommands: Commands {
    var body: some Commands {
        CommandMenu("Virtual Machine") { HvfVirtualMachineMenuContent() }
    }
}

/// SwiftUI rebuilds a menu bar menu from its views as the menu opens, so the items follow the
/// window in front and its session's state at that moment.
struct HvfVirtualMachineMenuContent: View {
    @ObservedObject var target = HvfVirtualMachineMenuTarget.shared
    @FocusedValue(\.hvfVMSettings) private var showSettings
    @FocusedValue(\.libraryVMMenu) private var libraryVM

    var body: some View {
        Button("Settings…") {
            if let showSettings { showSettings() }
            else if let display = target.display { display.show(.settings) }
            else { libraryVM?.requestSettings() }
        }
        .keyboardShortcut(",", modifiers: .command)
        .disabled(target.display == nil && showSettings == nil && libraryVM?.canShowSettings != true)
        Divider()
        if let display = target.display {
            HvfVirtualMachineSessionMenuItems(display: display, session: display.session, audio: display.session.audioNotice)
        } else if let libraryVM {
            libraryVM
        } else {
            HvfVirtualMachineMenuItems(state: HvfVirtualMachineMenuState(session: nil), startApps: nil) { _ in }
        }
    }
}

private struct HvfVirtualMachineSessionMenuItems: View {
    let display: HvfDisplayWindowState
    @ObservedObject var session: HvfEngineSession
    @ObservedObject var audio: HvfAudioNotice

    var body: some View {
        let boot = session.guestBoot
        HvfVirtualMachineMenuItems(state: HvfVirtualMachineMenuState(session: session), startApps: display.startApps) {
            if case .mute = $0, session.guestBoot != boot { return }
            if case .startApp = $0, session.guestBoot != boot { return }
            if case .sendKey = $0, session.guestBoot != boot { return }
            if case .takeSnapshot = $0, session.guestBoot != boot { return }
            if case .copyFiles = $0, session.guestBoot != boot { return }
            if case .copyFromWindows = $0, session.guestBoot != boot { return }
            if case .openWindowsShare = $0, session.guestBoot != boot { return }
            display.perform($0)
        }
    }
}

struct HvfVirtualMachineMenuItems: View {
    let state: HvfVirtualMachineMenuState
    let startApps: HvfGuestStartAppsController?
    let perform: @MainActor (HvfVirtualMachineMenuAction) -> Void

    var body: some View {
        Button("Save Screenshot…") { perform(.saveScreenshot) }.disabled(!state.savesScreen)
            .accessibilityIdentifier("runtime.saveScreenshot")
        Button("Copy Files to VM…") { perform(.copyFiles) }.disabled(!state.copiesFiles)
            .accessibilityIdentifier("runtime.copyFiles")
        if !state.linux {
            Button("Copy File from Windows…") { perform(.copyFromWindows) }.disabled(!state.copiesFromWindows)
                .accessibilityIdentifier("runtime.copyFromWindows")
        }
        if state.sharesFolder {
            Menu("Shared Folder") {
                Button("Show in Finder") { perform(.showSharedFolder) }
                    .accessibilityIdentifier("runtime.share.finder")
                if !state.linux {
                    Button("Open in Windows") { perform(.openWindowsShare) }.disabled(!state.opensWindowsShare)
                        .accessibilityIdentifier("runtime.share.windows")
                }
            }
        }
        Button("Send Ctrl+Alt+Delete") { perform(.ctrlAltDelete) }.disabled(!state.sendsKeys)
        Menu("Send Key") {
            Button(state.linux ? "Super" : "Windows Key") { perform(.sendKey("win")) }
            Button("Alt+Tab") { perform(.sendKey("alt+tab")) }
            if !state.linux {
                Button("Ctrl+Shift+Esc — Task Manager") { perform(.sendKey("ctrl+shift+esc")) }
                Button("Windows+E — File Explorer") { perform(.sendKey("win+e")) }
            }
            Divider()
            Button("Print Screen") { perform(.sendKey(HvfModifierChord.printScreen)) }
            Button("Insert") { perform(.sendKey("insert")) }
            Button("Delete") { perform(.sendKey("delete")) }
            Button("Home") { perform(.sendKey("home")) }
            Button("End") { perform(.sendKey("end")) }
            Button("Page Up") { perform(.sendKey("pageup")) }
            Button("Page Down") { perform(.sendKey("pagedown")) }
            Menu("Function Keys") {
                ForEach(1..<13, id: \.self) { n in Button("F\(n)") { perform(.sendKey("f\(n)")) } }
            }
        }
        .disabled(!state.sendsKeys)
        .accessibilityIdentifier("runtime.sendKey")
        if !state.linux { Button("Open Snipping Tool") { perform(.screenCapture) }.disabled(!state.sendsKeys) }
        Divider()
        Button(state.muted ? "Unmute Sound" : "Mute Sound") { perform(.mute(!state.muted)) }
            .disabled(!state.canMute)
            .accessibilityIdentifier("runtime.muteSound")
        Button(HvfPauseControl<EmptyView>.title(paused: state.paused)) { perform(.pause) }.disabled(!state.pauses)
        Button("Suspend") { perform(.suspend) }.disabled(!state.suspends)
        Button("Take Snapshot") { perform(.takeSnapshot) }.disabled(!state.takesSnapshot)
            .accessibilityIdentifier("runtime.takeSnapshot")
        Button("Restart") { perform(.restart) }.disabled(!state.restarts)
        Button(state.discardChanges ? "Shut Down and Discard Changes" : "Shut Down") { perform(.stop) }.disabled(!state.stops)
        Divider()
        Button("Insert Disc Image…") { perform(.insertDisc) }.disabled(!state.takesDisc)
        Button("Eject Disc Image") { perform(.ejectDisc) }.disabled(!state.hasDisc)
        if !state.linux { windowsItems }
    }

    @ViewBuilder private var windowsItems: some View {
        Divider()
        Menu("Windows Apps") {
            if let reason = state.windowsAppsUnavailable {
                Button(reason) {}.disabled(true)
            } else if let startApps {
                HvfGuestStartAppsMenuItems(apps: startApps, perform: perform)
            }
        }
        .accessibilityIdentifier("runtime.windowsApps")
        Button("Show Open Windows") { perform(.windows) }.disabled(!state.listsWindows)
            .accessibilityIdentifier("runtime.windows.open")
        if state.secondDisplay {
            Button("Show Second Display") { perform(.secondDisplay) }.disabled(!state.secondDisplayAvailable)
                .accessibilityIdentifier("runtime.secondDisplay")
        }
        Button(HvfAppWindows.menuTitle(on: state.appWindowsOn)) { perform(.appWindows) }.disabled(!state.appWindowsAvailable)
            .keyboardShortcut(HvfAppWindows.shortcut)
            .accessibilityIdentifier("runtime.appWindows")
        if state.appWindowsOn { // the VM window shows the taskbar anyway
            Button(HvfAppWindows.taskbarMenuTitle(shown: state.taskbarShown)) { perform(.taskbar) }
                .accessibilityIdentifier("runtime.appWindows.taskbar")
        }
    }
}

extension HvfAppWindows {
    /// ⌃⌘C enters and leaves App Windows; the Mac keeps it from Windows (HvfHostKeyCommand.isReservedForMac).
    static let shortcut = KeyboardShortcut("c", modifiers: [.control, .command])
}

/// The same pinned, recent and other apps as in the Dock menu.
struct HvfGuestStartAppsMenuItems: View {
    @ObservedObject var apps: HvfGuestStartAppsController
    let perform: @MainActor (HvfVirtualMachineMenuAction) -> Void

    var body: some View {
        let shown = apps.menuApps
        if shown.isEmpty { Button(apps.statusText) {}.disabled(true) }
        ForEach(shown) { app in
            Button { perform(.startApp(app)) } label: {
                if apps.isPinned(app) { Label(app.name, systemImage: "pin.fill") }
                else { Text(app.name) }
            }
        }
        Divider()
        Button("All Apps…") { perform(.allApps) }
        Button("Refresh List") { perform(.refreshApps) }.disabled(apps.status == .loading)
    }
}
#endif
