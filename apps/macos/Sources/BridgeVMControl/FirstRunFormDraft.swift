import SwiftUI

/// Keep an unsubmitted form in its owning window while SwiftUI rearranges the library.
struct FirstRunFormDraft {
    var displayName = "Windows 11"
    var diskPath = ""
    var varsPath = ""
    var vtpmPath = ""
    var vtpmPackagePath = ""
    var vtpmCodePath = ""
    /// The user opened the collapsed UEFI variables and TPM group (FirstRunImportFields).
    var originalVMFilesOpened = false
    var memGiB = CreateVMMemoryOptions.current.recommendedMiB / 1024
    var cpuCount = 4

    /// Open on request or for a UEFI or TPM path, and kept open while one is set, so the page never
    /// hides a file it imports. Recovery files kept without a TPM folder are not imported.
    var showsOriginalVMFiles: Bool {
        get { originalVMFilesOpened || !varsPath.isEmpty || !vtpmPath.isEmpty }
        set { originalVMFilesOpened = newValue || !varsPath.isEmpty || !vtpmPath.isEmpty }
    }
}

private struct FirstRunFormDraftKey: EnvironmentKey {
    static let defaultValue: Binding<FirstRunFormDraft>? = nil
}

extension EnvironmentValues {
    var firstRunFormDraft: Binding<FirstRunFormDraft>? {
        get { self[FirstRunFormDraftKey.self] }
        set { self[FirstRunFormDraftKey.self] = newValue }
    }
}
