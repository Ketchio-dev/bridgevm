import SwiftUI
/// First launch offers creation/import and keeps accepted import recovery controls visible.
struct FirstRunView: View {
    @ObservedObject var library: LibraryModel
    @Environment(\.libraryWindowPresentation) private var presentation

    @Environment(\.firstRunFormDraft) private var windowDraft
    @State private var standaloneDraft = FirstRunFormDraft()

    private var showsImport: Bool {
        presentation?.wrappedValue.showsImportDraft == true || library.selectedID == LibraryModel.firstRunImportSelectionID
            || library.firstRunImportBusy || library.firstRunImport.publishedConfig != nil
    }

    var body: some View {
        let draft = windowDraft ?? $standaloneDraft
        Group {
            if showsImport {
                let showsInputs = !library.firstRunImportBusy && library.firstRunImport.publishedConfig == nil
                let status = FirstRunImportStatusView(library: library,
                    hint: FirstRunImportStatusView.hint(displayName: draft.wrappedValue.displayName, diskPath: draft.wrappedValue.diskPath,
                                                         linux: draft.wrappedValue.linux),
                    recoveryIssue: recoveryIssue(draft.wrappedValue), installs: draft.wrappedValue.installsLinux, importAction: { runImport(draft.wrappedValue) })
                VStack(spacing: 0) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 24) {
                            VStack(alignment: .leading, spacing: 8) {
                                if let presentation, presentation.wrappedValue.showsImportDraft {
                                    Button { presentation.wrappedValue.showsImportDraft = false } label: {
                                        Label("Back to Get Started", systemImage: "chevron.backward")
                                    }
                                    .buttonStyle(.link)
                                    .keyboardShortcut(.cancelAction)
                                    .accessibilityIdentifier("bridgevm.first-run.back")
                                }
                                Text("Import a VM").font(.system(size: 28, weight: .bold))
                                if showsInputs {
                                    Text(draft.wrappedValue.installsLinux
                                        ? "BridgeVM creates an empty disk and starts the installer from your ISO. Keep the ISO where it is until Linux is installed."
                                        : "BridgeVM makes a RAW copy in your library. Your original disk stays intact.").foregroundStyle(.secondary)
                                }
                            }
                            if showsInputs {
                                FirstRunImportFields(displayName: draft.displayName, diskPath: draft.diskPath, varsPath: draft.varsPath,
                                    vtpmPath: draft.vtpmPath, vtpmPackagePath: draft.vtpmPackagePath, vtpmCodePath: draft.vtpmCodePath,
                                    showsOriginalVMFiles: draft.showsOriginalVMFiles, linux: draft.linux,
                                    installsLinux: draft.wrappedValue.installsLinux, diskGiB: draft.diskGiB, memGiB: draft.memGiB, cpuCount: draft.cpuCount)
                            } else {
                                status.frame(maxWidth: 620)
                            }
                        }
                        .padding(28)
                        .frame(maxWidth: 900, alignment: .leading)
                        .frame(maxWidth: .infinity)
                    }
                    if showsInputs {
                        Divider()
                        status
                            .padding(.horizontal, 28)
                            .padding(.vertical, 12)
                            .frame(maxWidth: 900)
                            .frame(maxWidth: .infinity)
                            .background(.bar)
                    }
                }
            } else {
                welcome(in: presentation, diskPath: draft.diskPath)
            }
        }
        .background(LibraryAppearance.canvas)
        .navigationTitle(showsImport ? "Import VM" : "Get Started")
    }

    func welcome(in presentation: Binding<LibraryWindowPresentation>?, diskPath: Binding<String>) -> FirstRunWelcomeView {
        // A new form never shows an earlier import's error.
        let openImport = { library.discardFirstRunImportFailure(); presentation?.wrappedValue.showsImportDraft = true }
        return FirstRunWelcomeView(createAction: { presentation?.wrappedValue.sheet = .create(installer: nil) },
                            importAction: openImport, dropAction: { choice, url in
            guard let presentation else { return false }
            switch choice {
            case .installer:
                presentation.wrappedValue.sheet = .create(installer: url)
            case .disk:
                diskPath.wrappedValue = url.path
                openImport()
            }
            return true
        })
    }

    private func recoveryIssue(_ draft: FirstRunFormDraft) -> FirstRunImport.ValidationError? {
        guard !draft.linux, FirstRunImportVTPMValidation.trimmed(draft.vtpmPath) != nil,
              case .failure(let error) = FirstRunImportVTPMValidation.recoveryFiles(
                package: draft.vtpmPackagePath, code: draft.vtpmCodePath) else { return nil }
        return error
    }

    private func runImport(_ draft: FirstRunFormDraft) {
        guard !library.firstRunImportBusy else { return }
        if let presentation, presentation.wrappedValue.showsImportDraft {
            library.proMode = false
            library.selectedID = LibraryModel.firstRunImportSelectionID
            presentation.wrappedValue.showsImportDraft = false
        }
        let state = draft.linux ? nil : FirstRunImportVTPMValidation.trimmed(draft.vtpmPath)
        let inputs = FirstRunImport.Inputs(
            displayName: draft.displayName, diskPath: draft.diskPath, varsPath: draft.linux ? "" : draft.varsPath,
            vtpmStateDir: state, vtpmRecoveryPackagePath: state == nil ? nil : draft.vtpmPackagePath,
            vtpmRecoveryCodePath: state == nil ? nil : draft.vtpmCodePath,
            memMiB: draft.memGiB * 1024, cpuCount: draft.cpuCount, linux: draft.linux, diskGiB: draft.diskGiB)
        Task { await library.importExistingHvfVM(inputs) }
    }
}
