import SwiftUI
import AppKit

/// Every action for one VM, in one order. The workspace row's context menu and actions menu and the
/// dashboard's More Actions menu all show this.
struct LibraryVMContextMenu: View {
    @Environment(\.libraryWindowPresentation) private var windowPresentation
    @ObservedObject var library: LibraryModel
    let config: VMConfig
    /// Duplicate waits until the VM stops.
    var running = false
    /// Set in the menu bar, which the window's environment doesn't reach and which has its own Settings…, with ⌘,.
    var menuBar: Binding<LibraryWindowPresentation>?
    private var presentation: Binding<LibraryWindowPresentation>? { menuBar ?? windowPresentation }

    private var isPinned: Bool { library.pinnedSlugs.contains(config.slug) }

    func togglePin() {
        library.setPinned(!isPinned, for: config)
    }

    var body: some View {
        if menuBar == nil {
            // The VM's dashboard opens its Settings sheet once it shows this VM.
            Button("Settings…", systemImage: "gearshape") {
                library.selectedID = config.slug
                presentation?.wrappedValue.settingsRequest = .init(slug: config.slug)
            }
            // Reads without creating a session: every row builds this menu.
            .disabled(library.shouldShowWindowsInstall(for: config) || !library.hasHvfRuntimeDetail(config))
        }
        Button("Show in Finder", systemImage: "folder") {
            library.revealBundleInFinder(config) { NSWorkspace.shared.activateFileViewerSelecting($0) }
        }
        let pinned = isPinned
        let pinTitle: LocalizedStringKey = pinned ? "Unpin" : "Pin to Top"
        Button(pinTitle, systemImage: pinned ? "pin.slash" : "pin", action: togglePin)
        if !running {
            let apps = library.pinnedWindowsApps(for: config)
            if !apps.isEmpty {
                let suspended = HvfSuspend.isSuspended(bundlePath: config.bundlePath)
                Menu(suspended ? "Resume and Open App" : "Start and Open App", systemImage: "app") {
                    ForEach(apps) { app in
                        Button(app.name) {
                            Task { await library.openPinnedApp(app, in: config) }
                        }
                    }
                    Divider()
                    Menu("Unpin", systemImage: "pin.slash") {
                        ForEach(apps) { app in Button(app.name) { library.unpinWindowsApp(app, for: config) } }
                    }
                }
                .accessibilityIdentifier("bridgevm.library.vm.start-app")
            }
        }
        Divider()
        Toggle("Start when BridgeVM opens", isOn: Binding(
            get: { library.startsWithBridgeVM(config) },
            set: { library.setStartWithBridgeVM($0, for: config) }))
            .disabled(!library.canSetStartWithBridgeVM(for: config))
            .help("Hold Option while opening BridgeVM to skip automatic startup.")
        if config.engineKind == .hvfEngine, let session = library.hvfRuntimeSessions.existingRecord(slug: config.slug)?.session {
            HvfPauseMenuItem(session: session)
            HvfSuspendMenuItem(session: session)
            HvfRestartMenuItem(session: session)
            HvfDiscMenuItem(session: session)
        }
        if library.canDiscardSuspendedState(config) {
            Button("Discard Suspended State…", systemImage: "trash") { library.confirmDiscardSuspendedState(config) }
                .accessibilityIdentifier("bridgevm.library.vm.discard-suspended")
        }
        if config.engineKind == .hvfEngine, config.installPending != true {
            Button { presentation?.wrappedValue.cloneSource = library.requestWindowsClone(config) } label: {
                Label("Duplicate…", systemImage: "plus.square.on.square")
            }
            .disabled(running || library.cloningSlugs.contains(config.slug))
            Button { chooseMoveDestination() } label: {
                Label("Move to Another Folder…", systemImage: "folder.badge.gearshape")
            }
            .disabled(library.movingSlugs.contains(config.slug))
        }
        Divider()
        Button("Refresh Library", systemImage: "arrow.clockwise", action: refresh)
        Divider()
        Button(role: .destructive) { presentation?.wrappedValue.deletionTarget = library.requestDeletion(config) } label: {
            Label("Delete…", systemImage: "trash")
        }
        .disabled(library.deletingSlugs.contains(config.slug)
                  || library.cloningSlugs.contains(config.slug)
                  || library.movingSlugs.contains(config.slug))
    }

    /// Checks the VM process and reads the library again: messages tell users to choose Refresh Library.
    func refresh() {
        library.model(for: config).refreshStatus()
        library.reload()
    }

    var moveMessage: String? {
        library.disambiguatingID(for: config).map { "Move “\(config.name)” (VM ID: \($0))" }
    }

    private func chooseMoveDestination() {
        guard library.admitBundleMove(config) else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if let moveMessage { panel.message = moveMessage }
        panel.prompt = "Move Here"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        library.moveWindowsHVFBundle(config, to: destination)
    }
}
