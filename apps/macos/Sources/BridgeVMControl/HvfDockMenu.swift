#if canImport(AppKit)
import AppKit
import SwiftUI

/// The Dock icon's menu: Pause or Resume for each VM window, plus Windows' Start menu, apps, App Windows and taskbar.
/// In App Windows the VM window is hidden, and the Dock is where a Mac user looks for them.
@MainActor
enum HvfDockMenu {
    enum Action: Equatable {
        case startMenu, startApp(HvfGuestStartApp), allApps, appWindows, taskbar, pause(resume: Bool)
    }

    /// One menu line: `action` nil is a label.
    struct Entry: Equatable {
        let title: String
        let action: Action?
    }

    static let startMenuTitle = "Windows Start Menu"

    /// The lines for one VM, by the Virtual Machine menu's rules (HvfVirtualMachineMenuState). `apps` and `appsStatus`
    /// are the Windows Apps submenu's (HvfGuestStartAppsController.menuApps, statusText).
    static func entries(state: HvfVirtualMachineMenuState, apps: [HvfGuestStartApp], appsStatus: String) -> [Entry] {
        var entries: [Entry] = []
        if state.sendsKeys && !state.linux { entries.append(Entry(title: startMenuTitle, action: .startMenu)) }
        if state.windowsAppsUnavailable == nil {
            if apps.isEmpty { entries.append(Entry(title: appsStatus, action: nil)) }
            entries += apps.map { Entry(title: $0.name, action: .startApp($0)) }
            entries.append(Entry(title: "All Apps…", action: .allApps))
        }
        if state.appWindowsAvailable {
            entries.append(Entry(title: HvfAppWindows.menuTitle(on: state.appWindowsOn), action: .appWindows))
        }
        if state.appWindowsOn {
            entries.append(Entry(title: HvfAppWindows.taskbarMenuTitle(shown: state.taskbarShown), action: .taskbar))
        }
        if state.pauses {
            entries.append(Entry(title: HvfPauseControl<EmptyView>.title(paused: state.paused),
                                 action: .pause(resume: state.paused)))
        }
        return entries
    }

    /// NSApp's but in tests.
    static var appIsActive: @MainActor () -> Bool = { NSApp.isActive }
    static var activateApp: @MainActor () -> Void = { NSApp.activate(ignoringOtherApps: true) }

    /// macOS leaves the app in the background for a choice in its Dock menu: Start and a started app opened behind the
    /// Mac app in front. BridgeVM comes forward first, and the choice waits a moment for it: the app window that
    /// becomes key then takes Windows' focus, which would close a Start opened before.
    static func whenActive(_ run: @escaping @MainActor () -> Void) {
        guard !appIsActive() else { return run() }
        activateApp()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { MainActor.assumeIsolated(run) }
    }

    static func perform(_ action: Action, display: HvfDisplayWindowState) {
        switch action {
        case .startMenu:
            // The Windows key alone, pressed and released: Start opens, in App Windows as a window of its own.
            if !display.session.sendToolbarKey("win") { display.tell("Couldn’t open the Start menu. Try again in a moment.") }
        case let .startApp(app): display.perform(.startApp(app))
        case .allApps: display.perform(.allApps)
        case .appWindows: display.perform(.appWindows)
        case .taskbar: display.perform(.taskbar)
        case let .pause(resume):
            // The VM menu rechecks availability, but its toggle must still mean what the Dock item said.
            guard display.session.pause.showsResume == resume else { return }
            display.perform(.pause)
        }
    }

    /// The menu for the VM windows and pins in the library. A VM's name heads its lines when more than
    /// one VM has a window. Opening it asks Windows for its apps again when the list is stale, as the menu bar does.
    static func make(displays: [HvfDisplayWindowState], library: LibraryModel? = nil) -> NSMenu? {
        let menu = NSMenu()
        for display in displays {
            let session = display.session
            let boot = session.guestBoot
            let state = HvfVirtualMachineMenuState(session: session)
            if state.windowsAppsUnavailable == nil { display.startApps.loadIfStale() }
            let lines = entries(state: state, apps: display.startApps.menuApps, appsStatus: display.startApps.statusText)
            guard !lines.isEmpty else { continue }
            if displays.count > 1 {
                if !menu.items.isEmpty { menu.addItem(.separator()) }
                var title = session.displayTitle
                if let vm = session.config.libraryContext?.config,
                   displays.contains(where: { $0 !== display && $0.session.displayTitle == title }) {
                    title += " (\(vm.slug))"
                }
                menu.addItem(withTitle: title, action: nil, keyEquivalent: "").isEnabled = false
            }
            for line in lines {
                let item = NSMenuItem(title: line.title, action: nil, keyEquivalent: "")
                if let action = line.action {
                    if case let .startApp(app) = action, display.startApps.isPinned(app) {
                        item.image = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: "Pinned")
                    }
                    // The guest can restart while the menu is open or while BridgeVM comes forward.
                    let dispatch: @MainActor () -> Void = { [weak display] in
                        guard let display, display.session.guestBoot == boot else { return }
                        perform(action, display: display)
                    }
                    let run = HvfMenuAction {
                        // Pause and Resume control the VMM without bringing a guest window to the front.
                        if case .pause = action { dispatch() } else { whenActive(dispatch) }
                    }
                    item.target = run
                    item.action = #selector(HvfMenuAction.run)
                    item.representedObject = run // the item keeps its target
                } else {
                    item.isEnabled = false
                }
                menu.addItem(item)
            }
        }
        if let library { addLibraryPins(to: menu, library: library) }
        return menu.items.isEmpty ? nil : menu
    }

    /// AppKit takes a new menu on every click. Reading pins must not create a runtime or start a VM.
    private static func addLibraryPins(to menu: NSMenu, library: LibraryModel) {
        let counts = library.vmNameCounts
        let pinned = library.pinnedSlugs
        var separate = !menu.items.isEmpty
        for vm in library.vms {
            let pins = library.pinnedWindowsApps(for: vm)
            let primary = pinned.contains(vm.slug) ? library.primaryRuntimeAction(for: vm) : nil
            guard primary != nil || !pins.isEmpty else { continue }
            if separate { menu.addItem(.separator()); separate = false }
            let name = counts[vm.name] == 1 ? vm.name : "\(vm.name) (\(vm.slug))"
            if let primary {
                let title = primary == "Open Display" ? "Open Display for \(name)" : "\(primary) \(name)"
                let item = menu.addItem(withTitle: title, action: #selector(HvfMenuAction.run), keyEquivalent: "")
                let run = HvfMenuAction { [weak library] in
                    whenActive {
                        guard let library, library.vms.contains(vm), library.pinnedSlugs.contains(vm.slug),
                              library.primaryRuntimeAction(for: vm) == primary else { return }
                        if !LibraryDashboardPrimaryAction.perform(config: vm, model: library.model(for: vm), library: library) {
                            ControlLibraryWindow.show(vm, in: library)
                        }
                    }
                }
                item.target = run
                item.representedObject = run
            }
            guard !pins.isEmpty else { continue }
            let verb = HvfSuspend.isSuspended(bundlePath: vm.bundlePath) ? "Resume" : "Start"
            let title = "\(verb) \(name) and Open App"
            let submenu = NSMenu(title: title)
            menu.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = submenu
            for app in pins {
                let item = submenu.addItem(withTitle: app.name, action: #selector(HvfMenuAction.run), keyEquivalent: "")
                let run = HvfMenuAction { [weak library] in
                    guard let library, library.vms.contains(vm), library.pinnedWindowsApps(for: vm).contains(app) else { return }
                    whenActive { Task { await library.openPinnedApp(app, in: vm) } }
                }
                item.target = run
                item.representedObject = run
            }
        }
    }
}

/// A menu item's action as a closure.
final class HvfMenuAction: NSObject {
    private let body: @MainActor () -> Void
    init(_ body: @escaping @MainActor () -> Void) { self.body = body }
    @MainActor @objc func run() { body() }
}
#endif
