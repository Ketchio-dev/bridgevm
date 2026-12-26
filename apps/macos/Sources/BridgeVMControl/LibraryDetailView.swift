import SwiftUI
struct LibraryDetailView: View {
    @ObservedObject var library: LibraryModel

    var body: some View {
        // Keep the same view and its draft fields while switching between the
        // two empty-library entry routes.
        if library.selectedID == LibraryModel.firstRunImportSelectionID
            || (library.selectedID == nil && library.vms.isEmpty) {
            FirstRunView(library: library)
        } else if let record = library.selectedRetainedControl {
            RetainedControlDetailView(library: library, record: record)
        } else if library.selectedID == LibraryModel.hvfEngineSelectionID {
            HvfEngineView(session: library.experimentalHvfRuntimeSession())
        } else if let detail = library.selectedDetail {
            if library.shouldShowWindowsInstall(for: detail.config) {
                if library.canShowWindowsInstall(for: detail.config) {
                    HvfWindowsInstallView(config: detail.config, library: library,
                                          session: library.windowsInstallSession(for: detail.config))
                        .id(detail.config.slug)
                } else {
                    VStack(spacing: 12) {
                        Text(detail.config.name).font(.headline).lineLimit(2).truncationMode(.middle)
                        if let id = library.disambiguatingID(for: detail.config) {
                            Text("VM ID: \(id)").font(.caption.monospaced())
                        }
                        if (try? detail.config.bundleIsAbsent()) == true {
                            Text(HvfWindowsInstallPlan.missingBundle).foregroundStyle(.secondary)
                            Text(detail.config.bundlePath).textSelection(.enabled)
                        } else {
                            Text(LibraryModel.unreadableInstallRequest).foregroundStyle(.secondary)
                        }
                        Button("Check Again") { library.reload() }
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("bridgevm.windows.install.preparation.failed")
                }
            } else if let session = library.hvfRuntimeDetailSession(for: detail.config) {
                HvfEngineView(session: session).id(ObjectIdentifier(session))
            } else {
                LibraryUnavailableRuntimeDetail(config: detail.config, library: library)
            }
        } else if library.vms.isEmpty {
            FirstRunView(library: library)
        } else {
            LibraryEmptyState()
        }
    }
}

struct RetainedControlDetailView: View {
    @ObservedObject var library: LibraryModel
    let record: LibraryRetainedControlRecord

    var body: some View {
        record.descriptor.detail { library.dismissRetainedControl(record.id) }
    }
}

struct LibraryEmptyState: View {
    var body: some View {
        ContentUnavailableView("Select a virtual machine", systemImage: "desktopcomputer",
            description: Text("Choose a VM from the list to see its status and settings."))
    }
}
