import Foundation
import SwiftUI
#if canImport(AppKit)
import AppKit
#endif
struct ContentView: View {
    @ObservedObject var library: LibraryModel
    @State private var presentation = LibraryWindowPresentation()
    @ObservedObject private var requests = LibraryWindowRequests.shared
    @State private var libraryQuery = ""
    @State private var showingCompactList = false
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    private var allowsVMComparison: Bool {
        library.selectedID != LibraryModel.firstRunImportSelectionID && library.selectedRetainedControl == nil
    }

    private var menuItems: LibraryVirtualMachineMenuItems? {
        guard !library.proMode, presentation.sheet == nil, presentation.cloneSource == nil, presentation.deletionTarget == nil,
              let config = library.vms.first(where: { $0.slug == library.selectedID }) else { return nil }
        return LibraryVirtualMachineMenuItems(library: library, config: config, presentation: $presentation)
    }

    var body: some View {
        GeometryReader { geometry in
            if library.proMode && allowsVMComparison {
                FleetTableView(library: library) { showingCompactList = false }
            } else if geometry.size.width < 850 {
                CompactLibraryNavigation(library: library, query: $libraryQuery, showingList: $showingCompactList)
            } else {
                let wide = geometry.size.width >= 1100
                libraryNavigation
                    .onChange(of: wide, initial: true) { _, wide in
                        columnVisibility = wide ? .all : .doubleColumn
                    }
            }
        }
        .onChange(of: library.selectedID) { _, selection in
            if selection != nil { showingCompactList = false }
        }
        .tint(LibraryAppearance.accent)
        .background(LibraryAppearance.canvas)
        .environment(\.libraryWindowPresentation, $presentation)
        .focusedSceneValue(\.libraryVMMenu, menuItems)
        .onChange(of: requests.createRequested, initial: true) { requests.take(into: &presentation) }
        // A small window shows the dashboard, where Settings opens, even when this VM was already selected.
        .onChange(of: presentation.settingsRequest) { _, slug in if slug != nil { showingCompactList = false } }
        .sheet(item: $presentation.sheet) { sheet in
            switch sheet {
            case .palette:
                CommandPaletteView(library: library, showDashboard: { showingCompactList = false }) {
                    presentation.newVM()
                }
            case .create:
                CreateVMSheet(library: library, draft: $presentation.newVMDraft)
            }
        }
        .sheet(item: $presentation.cloneSource) { cfg in
            CloneWindowsHVFSheet(library: library, config: cfg)
        }
        .confirmationDialog(
            presentation.deletionTarget.map { LibraryDeletionPrompt(config: $0, rootURL: library.rootURL).title } ?? "",
            isPresented: Binding(
                get: { presentation.deletionTarget != nil },
                set: { if !$0 { presentation.deletionTarget = nil } }
            ),
            titleVisibility: .visible,
            presenting: presentation.deletionTarget
        ) { config in
            Button(LibraryDeletionPrompt(config: config, rootURL: library.rootURL).confirmTitle, role: .destructive) {
                library.confirmDeletion(config)
            }
            Button("Cancel", role: .cancel) { }
        } message: { config in
            Text(LibraryDeletionPrompt(config: config, rootURL: library.rootURL).message)
        }
        .modifier(LibraryOperationAlerts(library: library))
        .toolbar {
            if allowsVMComparison && !library.proMode && library.vms.count > 1 {
                ToolbarItem(placement: .primaryAction) {
                    Button { library.proMode = true } label: {
                        Label("Compare VMs", systemImage: "tablecells")
                    }
                    .help("Compare VM configurations")
                    .accessibilityIdentifier("bridgevm.library.toolbar.compare")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button { presentation.sheet = .palette } label: {
                    Label("Command Palette", systemImage: "magnifyingglass")
                }
                .keyboardShortcut("k", modifiers: .command)
                .help("Search commands or VMs (⌘K)")
                .accessibilityIdentifier("bridgevm.library.toolbar.palette")
            }
        }
    }

    @ViewBuilder
    private var libraryNavigation: some View {
        if library.vms.isEmpty && library.libraryIssues.isEmpty {
            NavigationSplitView(columnVisibility: $columnVisibility) {
                sidebar
            } detail: {
                LibraryDashboardRoute(library: library)
            }
        } else {
            NavigationSplitView(columnVisibility: $columnVisibility) {
                sidebar
            } content: {
                LibraryOverviewView(library: library, query: $libraryQuery)
                    .navigationSplitViewColumnWidth(min: 390, ideal: 480, max: 580)
            } detail: {
                LibraryDashboardRoute(library: library)
            }
        }
    }

    private var sidebar: some View {
        LibrarySidebar(library: library)
            .navigationSplitViewColumnWidth(min: 220, ideal: 240, max: 270)
    }
}

struct LibraryOverviewView: View {
    @ObservedObject var library: LibraryModel

    @Binding var query: String

    var body: some View {
        LibraryWorkspaceList(library: library, query: $query)
    }
}

/// The library deletion confirmation dialog's wording. It names the bundle the
/// deletion removes, never a stale saved path the user would find empty. A running
/// VM's Delete is refused before this dialog, so it gives no shut-down advice.
struct LibraryDeletionPrompt: Equatable {
    let title: String
    let confirmTitle: String
    let message: String

    init(config: VMConfig, rootURL: URL) {
        if let target = VMLibrary.deletionTarget(for: config, rootURL: rootURL) {
            title = "Delete “\(config.name)”?"
            confirmTitle = "Delete VM and Disk"
            message = "You can’t undo this. BridgeVM deletes the VM’s settings, disk and snapshots in \(Self.shown(target.path))."
        } else {
            title = "Remove “\(config.name)” from the library?"
            confirmTitle = "Remove from Library"
            message = "The VM’s files stay in \(Self.shown(config.bundlePath))."
        }
    }

    /// The path stays in the message so people can find the files; ~ keeps it short.
    static func shown(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }
}
