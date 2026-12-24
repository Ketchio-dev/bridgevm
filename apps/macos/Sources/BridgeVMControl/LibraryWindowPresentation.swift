import SwiftUI

struct LibraryWindowPresentation {
    var sheet: Sheet?
    var cloneSource: VMConfig?
    var deletionTarget: VMConfig?
    /// The VM whose dashboard should open its Settings sheet (Settings… in the VM actions menu).
    var settingsRequest: String?
    var newVMDraft = NewVMDraft()

    enum Sheet: Identifiable {
        case palette, create

        var id: Self { self }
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
    @Published var createRequested = false

    /// Opens Create unless a Create or Duplicate sheet is already open, so a filled-in form stays.
    func take(into presentation: inout LibraryWindowPresentation) {
        guard createRequested else { return }
        createRequested = false
        guard presentation.sheet != .create, presentation.cloneSource == nil else { return }
        presentation.newVM()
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
