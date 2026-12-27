import Foundation

/// Use New VM’s worker for installed disks and Linux installers. Never ask for TPM material or boot the VM.
struct NativeCLIImportDisk: Encodable {
    let schema: String
    let complete: Bool
    let id, displayName, warning, unavailableReason: String?

    var text: String {
        if let unavailableReason { return NativeCLITextValue.escaped(unavailableReason) + "\n" }
        let verb = schema == Self.linuxInstaller ? "Created" : "Imported"
        let imported = "\(verb) \(NativeCLITextValue.quoted(displayName ?? "")) (\(id ?? "")).\n"
        return imported + (warning.map { NativeCLITextValue.escaped($0) + "\n" } ?? "")
    }

    private static let linuxInstaller = "bridgevm.app-create-linux.v1"

    static func run(_ inputs: FirstRunImport.Inputs, libraryRoot: URL,
                    helper: URL = HvfMediaImportHelper.bundled) -> Self {
        let installing = inputs.linux && inputs.expectsInstaller == true
        if installing {
            guard VMLibrary.isInstallerISO(inputs.diskPath) else {
                return Self(.failed("Choose an ARM64 Linux installer ISO. For an installed disk, use import-linux."), linux: true, installing: true)
            }
            if let problem = HvfWindowsInstallISOCheck.inspect(isoPath: inputs.diskPath, linux: true).problem {
                return Self(.failed(problem), linux: true, installing: true)
            }
        }
        if let refusal = VMLibrary.storageLocationRefusal(inputs.storageDir, libraryRoot: libraryRoot) {
            return Self(.failed(refusal), linux: inputs.linux, installing: installing)
        }
        return Self(FirstRunImportWorker.run(inputs, libraryRoot: libraryRoot, snapshotHelper: helper) { stage in
            NativeCLI.write(stage.label + "\n", to: .standardError)
        }, linux: inputs.linux, installing: installing)
    }

    init(_ result: FirstRunImportResult, linux: Bool = false, installing: Bool = false) {
        schema = installing ? Self.linuxInstaller : linux ? "bridgevm.app-import-linux.v1" : "bridgevm.app-import-windows.v1"
        let saved: VMConfig?
        switch result {
        case .committed(let config):
            saved = config
            unavailableReason = nil
        case .publishedButUnsynced(let config, _):
            saved = config
            unavailableReason = "Import preserved but durable saving was not confirmed. Do not repeat it. Check the library entry: \(config.slug)"
        case .cancelled:
            saved = nil
            unavailableReason = "Import canceled. No VM was added."
        case .failed(let message):
            saved = nil
            unavailableReason = message
        }
        complete = unavailableReason == nil
        id = saved?.slug.precomposedStringWithCanonicalMapping
        displayName = saved?.displayName
        if installing && complete {
            warning = "Keep the ISO in place. Start the VM and finish installing Linux in its window."
        } else {
            warning = linux ? nil : saved.flatMap { HvfWindowsImportNotice.read(bundlePath: $0.bundlePath) }
        }
    }
}
