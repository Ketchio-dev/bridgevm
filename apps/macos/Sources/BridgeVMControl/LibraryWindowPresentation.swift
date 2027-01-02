import AppKit
import SwiftUI

struct LibraryWindowPresentation {
    var sheet: Sheet?
    var cloneSource: VMConfig?
    var deletionTarget: VMConfig?
    /// The VM whose dashboard should open its Settings sheet (Settings… in the VM actions menu).
    struct SettingsRequest: Equatable {
        let slug: String
        var section: HvfVMSettingsSheet.Destination? = nil
    }
    var settingsRequest: SettingsRequest?
    var searchPreviewID: String?

    func previewingAnotherVM(_ selected: String?) -> Bool {
        searchPreviewID != nil && searchPreviewID != selected
    }
    var newVMDraft = NewVMDraft()
    /// Any sheet on the library window: a form, Settings or an alert.
    private(set) var sheetOpen = false

    /// The window's own sheet notifications cover every sheet, whichever view opened it.
    mutating func sheetChanged(_ note: Notification, on window: NSWindow?) {
        guard let window, note.object as? NSWindow === window else { return }
        sheetOpen = note.name == NSWindow.willBeginSheetNotification
    }

    enum Sheet: Identifiable {
        case palette, create

        var id: Self { self }
    }

    /// Carry over the choices still offered on this Mac, never an old storage or shared folder.
    mutating func replaceWindowsSetup(_ config: VMConfig, installer request: HvfWindowsInstallRequest, reuseISO: Bool = true) {
        let installer = reuseISO ? request : nil
        newVM(file: installer.map { URL(fileURLWithPath: $0.isoPath) })
        if let index = installer?.edition, let name = installer?.editionName {
            newVMDraft.previousEdition = HvfWindowsEdition(index: index, name: name)
        }
        if let cpus = config.cpuCount, (1...NewVMDraft.maximumCPUs).contains(cpus) { newVMDraft.cpuCount = cpus }
        if let memory = config.memMiB, CreateVMMemoryOptions.current.choicesMiB.contains(memory) { newVMDraft.memMiB = memory }
        if NewVMDraft.windowsDiskSizes.contains(request.diskGiB) { newVMDraft.diskGiB = request.diskGiB }
        newVMDraft.network = config.networkEnabled ?? true
        newVMDraft.shareClipboard = config.sharesClipboard
        newVMDraft.shareFolder = config.sharedFolder != nil
        newVMDraft.shareToWindowsOnly = config.windowsCopyFolder != nil
    }

    /// Opens a new form; `sheet = .create` alone opens the last one again.
    mutating func newVM(_ kind: NewVMDraft.Kind = .installWindows, file: URL? = nil) {
        newVMDraft = .new(kind, file: file)
        sheet = .create
    }
}

/// File > New VM… asks here; the library window opens Create once it is on screen.
@MainActor
final class LibraryWindowRequests: ObservableObject {
    static let shared = LibraryWindowRequests()
    @Published var requestedDraft: NewVMDraft?

    /// Opens Create unless a Create or Duplicate sheet is already open, so a filled-in form stays.
    func take(into presentation: inout LibraryWindowPresentation) {
        guard let draft = requestedDraft else { return }
        if presentation.sheet == .create || presentation.cloneSource != nil {
            requestedDraft = nil
            return
        }
        // A snapshot can be selected in the library's own Settings sheet.
        // SwiftUI can present Create only after that sheet has gone away.
        guard !presentation.sheetOpen || presentation.sheet == .palette else { return }
        requestedDraft = nil
        presentation.newVMDraft = draft
        presentation.sheet = .create
    }
}

private struct LibraryWindowPresentationKey: EnvironmentKey {
    static let defaultValue: Binding<LibraryWindowPresentation>? = nil
}

extension EnvironmentValues {
    var libraryWindowPresentation: Binding<LibraryWindowPresentation>? {
        get { self[LibraryWindowPresentationKey.self] }
        set { self[LibraryWindowPresentationKey.self] = newValue }
    }
}
