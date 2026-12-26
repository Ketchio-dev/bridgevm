import SwiftUI

/// The empty library's three choices, and a disk import's progress, result and recovery.
struct FirstRunView: View {
    @ObservedObject var library: LibraryModel
    @Environment(\.libraryWindowPresentation) private var presentation

    private var showsImport: Bool {
        library.firstRunImportBusy || library.firstRunImport.publishedConfig != nil
            || library.selectedID == LibraryModel.firstRunImportSelectionID
                && (library.firstRunImportError != nil || library.firstRunImport.cancelledDraft != nil)
    }

    var body: some View {
        Group {
            if showsImport {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        Text("Import a VM").font(.system(size: 28, weight: .bold))
                        FirstRunImportStatusView(library: library,
                            editAction: { editImport(in: presentation) },
                            newAction: { presentation?.wrappedValue.newVM(.importDisk) })
                            .frame(maxWidth: 620)
                    }
                    .padding(28)
                    .frame(maxWidth: 900, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
            } else {
                FirstRunWelcomeView(choose: { choose($0, file: $1, in: presentation) })
            }
        }
        .background(LibraryAppearance.canvas)
        .navigationTitle(showsImport ? "Import VM" : "Get Started")
    }

    func editImport(in presentation: Binding<LibraryWindowPresentation>?) {
        if let draft = library.firstRunImport.retryDraft { presentation?.wrappedValue.newVMDraft = draft }
        presentation?.wrappedValue.sheet = .create
    }

    func choose(_ kind: NewVMDraft.Kind, file: URL?, in presentation: Binding<LibraryWindowPresentation>?) {
        // A welcome drop can finish after the user has already opened a different form.
        guard presentation?.wrappedValue.sheet != .create else { return }
        library.discardFirstRunImportFailure() // a new form never shows an earlier import's error
        presentation?.wrappedValue.newVM(kind, file: file)
    }
}
