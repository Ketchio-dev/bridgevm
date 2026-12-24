import SwiftUI

/// Keep an unsubmitted form in its owning window while SwiftUI rearranges the library.
struct FirstRunFormDraft {
    var displayName = "Windows 11"
    /// The disk holds ARM64 Linux (experimental). A name the user typed stays.
    var linux = false {
        didSet {
            let names = ["Windows 11", "Linux"]
            if linux != oldValue, names.contains(displayName) { displayName = names[linux ? 1 : 0] }
        }
    }
    var diskPath = "" { didSet { isInstallerISO = VMLibrary.isInstallerISO(diskPath) } }
    private(set) var isInstallerISO = false
    /// A Linux installer ISO gets a new, empty disk.
    var installsLinux: Bool { linux && isInstallerISO }
    var diskGiB = 64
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
