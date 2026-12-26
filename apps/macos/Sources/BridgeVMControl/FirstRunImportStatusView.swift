import SwiftUI

struct FirstRunImportStatusView: View {
    @ObservedObject var library: LibraryModel
    /// Opens the form again as it was filled in.
    let editAction: () -> Void
    let newAction: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if library.firstRunImportBusy, let stage = library.firstRunImport.stage {
                VStack(alignment: .leading, spacing: 10) {
                    if let name = library.firstRunImport.displayName {
                        Text(name).font(.headline)
                    }
                    HStack(spacing: 8) {
                        if stage.conversionFraction == nil {
                            ProgressView().controlSize(.small).accessibilityHidden(true)
                        }
                        Text(stage.label).font(.callout).monospacedDigit()
                            .accessibilityIdentifier("bridgevm.first-run.import.stage")
                    }
                    if let fraction = stage.conversionFraction {
                        GeometryReader { track in
                            Capsule().fill(.quaternary)
                                .overlay(alignment: .leading) {
                                    Capsule().fill(.tint).frame(width: track.size.width * fraction)
                                }
                        }
                        .frame(height: 6)
                        .accessibilityHidden(true) // The stage text also carries the measured percent.
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .modifier(LibraryCardSurface())
            }
            if let draft = library.firstRunImport.cancelledDraft {
                Text(FirstRunImportStage.cancelled.label).font(.headline)
                Text(draft.name)
            }
            if library.firstRunImport.savedWithNotice, let saved = library.firstRunImport.publishedConfig,
                      let notice = library.firstRunImportError {
                VStack(alignment: .leading, spacing: 10) {
                    Label("Saved to library", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.secondary).font(.subheadline.weight(.semibold))
                        .accessibilityIdentifier("bridgevm.first-run.import.saved")
                    Text(saved.displayName).font(.title3.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Divider()
                    Label {
                        Text(notice).font(.callout)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                    .accessibilityIdentifier("bridgevm.first-run.import.error")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .modifier(LibraryCardSurface())
            } else if let error = library.firstRunImportError {
                Text(error).foregroundStyle(.red).font(.callout).accessibilityIdentifier("bridgevm.first-run.import.error")
            }
            VMPreparationQuitStatus(library: library)
            HStack {
                Spacer()
                if library.firstRunImport.publishedConfig != nil {
                    Button("Import Another VM…", action: newAction)
                        .disabled(library.firstRunImportBusy)
                    Button("Open Saved VM") {
                        Task { await library.recoverPublishedFirstRunImport() }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(library.firstRunImportBusy).accessibilityIdentifier("bridgevm.first-run.import.recover")
                } else if library.firstRunImport.cancelledDraft != nil {
                    Button("Get Started") { library.discardFirstRunImportFailure() }
                    Button("Edit Import…", action: editAction)
                        .keyboardShortcut(.defaultAction).accessibilityIdentifier("bridgevm.first-run.import.edit")
                } else if !library.firstRunImportBusy {
                    Button("Change and Try Again…", action: editAction)
                        .keyboardShortcut(.defaultAction).accessibilityIdentifier("bridgevm.first-run.import.edit")
                } else if library.firstRunImport.stage?.canCancel == true {
                    Button("Cancel") { library.firstRunImport.cancelHandle?.cancel() }
                        .accessibilityIdentifier("bridgevm.first-run.import.cancel")
                }
            }
            if library.firstRunImport.publishedConfig != nil, !library.firstRunImport.savedWithNotice {
                Text("Open the saved VM to use its existing files. To import another VM, give it a different name.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct VMPreparationQuitStatus: View {
    @ObservedObject var library: LibraryModel

    var body: some View {
        if library.quitAfterVMPreparation?.confirmed == true {
            HStack {
                Text("BridgeVM will quit when it finishes preparing the VM files.")
                Button("Cancel Quit") { library.quitAfterVMPreparation = nil }
            }
            .font(.callout)
        }
    }
}
