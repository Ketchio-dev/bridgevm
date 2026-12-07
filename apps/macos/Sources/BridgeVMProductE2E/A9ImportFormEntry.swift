import Foundation

/// The first-run import form is not a sheet, so its name field has no focus when the form
/// opens, and SwiftUI binds a value set through accessibility only while the field has focus.
/// A name set without focus imports under the default "Windows 11" (vTPM key account
/// `windows-11`). Choosing the inputs updates the view, which
/// then shows the bound name; a name that did not persist stops the run before the commit.
enum A9ImportFormEntry {
    static let name = "bridgevm.first-run.name"
    /// The UEFI and TPM choosers live in the form's collapsed "Keep BitLocker and boot settings"
    /// group, which SwiftUI omits from the accessibility tree until it is opened.
    static let originalVMFiles = "bridgevm.first-run.original-vm-files"

    static func enter(_ request: A9ImportRequest, ui: T17UIControlling) throws {
        try ui.press("bridgevm.first-run.import", timeout: 30)
        try ui.fill(request.vmName, identifier: name, timeout: 10)
        try ui.choose(path: request.sourceDiskPath, from: "bridgevm.first-run.disk.choose", timeout: 20)
        // The opener toggles, so expand only when the first chooser in it is not already present.
        if (try? ui.waitFor("bridgevm.first-run.vars.choose", timeout: 1)) == nil {
            try ui.expand(originalVMFiles, timeout: 10)
        }
        try ui.choose(path: request.sourceVarsPath, from: "bridgevm.first-run.vars.choose", timeout: 20)
        try ui.choose(path: request.sourceVtpmPath, from: "bridgevm.first-run.vtpm.choose", timeout: 20)
        try ui.choose(path: request.sourceVtpmPackagePath, from: "bridgevm.first-run.vtpm-package.choose", timeout: 20)
        try ui.choose(path: request.sourceVtpmCodePath, from: "bridgevm.first-run.vtpm-code.choose", timeout: 20)
        guard try ui.text(name, timeout: 10) == request.vmName else {
            throw T17Blocker(code: "input-selection-failed", detail: "import name field does not show the requested name after input selection")
        }
        try ui.press("bridgevm.first-run.import.commit", timeout: 15)
    }
}
