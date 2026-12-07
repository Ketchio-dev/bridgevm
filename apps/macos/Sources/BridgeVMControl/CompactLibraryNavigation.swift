import SwiftUI

/// Small windows show one destination at a time so the dashboard's controls fit beside their labels.
struct CompactLibraryNavigation: View {
    @ObservedObject var library: LibraryModel
    @Binding var query: String
    @Binding var showingList: Bool
    @State private var showingSidebar = false

    var body: some View {
        let hasLibrary = !library.vms.isEmpty || !library.libraryIssues.isEmpty || !library.retainedControlRecords.isEmpty
        let showsOverview = hasLibrary && (showingList || library.selectedID == nil)
        VStack(spacing: 0) {
            HStack {
                if hasLibrary && (!showsOverview || library.selectedID != nil) {
                    Button { showingList = !showsOverview } label: {
                        // The chevron points where the button goes: before "Virtual machines", after "VM details".
                        if showsOverview {
                            HStack(spacing: 4) { Text("VM details"); Image(systemName: "chevron.forward") }
                        } else {
                            Label("Virtual machines", systemImage: "chevron.backward")
                        }
                    }
                    .keyboardShortcut(showsOverview ? "]" : "[", modifiers: .command)
                    .accessibilityIdentifier(showsOverview ? "bridgevm.library.compact.detail" : "bridgevm.library.compact.list")
                }
                Spacer()
                Button { showingSidebar.toggle() } label: {
                    Image(systemName: "sidebar.leading")
                }
                .accessibilityLabel(showingSidebar ? "Hide Sidebar" : "Show Sidebar")
                .help(showingSidebar ? "Hide Sidebar" : "Show Sidebar")
                .popover(isPresented: $showingSidebar) {
                    LibrarySidebar(library: library, didShowOverview: {
                        showingSidebar = false
                        showingList = true
                    }, didShowRetained: {
                        showingSidebar = false
                        showingList = false
                    })
                    .frame(width: 250, height: 380)
                }
            }
            .padding(.horizontal, 18).padding(.vertical, 8)
            Divider()
            if showsOverview {
                LibraryWorkspaceList(library: library, query: $query, focusesSearchOnAppear: true, didSelect: { showingList = false })
            } else {
                LibraryDashboardRoute(library: library)
                    .background {
                        if !library.vms.isEmpty {
                            Button("Search VMs") { showingList = true }
                                .keyboardShortcut("f", modifiers: .command)
                                .focusable(false).accessibilityHidden(true).opacity(0)
                        }
                    }
            }
        }
        .onChange(of: library.selectedID) { _, id in
            if id != nil { showingSidebar = false }
        }
    }
}
