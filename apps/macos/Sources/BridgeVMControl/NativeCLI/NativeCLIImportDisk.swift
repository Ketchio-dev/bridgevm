import Foundation

/// Import through New VM's worker. Never ask for TPM material or boot the imported VM.
struct NativeCLIImportDisk: Encodable {
    let schema: String
    let complete: Bool
    let id, displayName, warning, unavailableReason: String?

    var text: String {
        if let unavailableReason { return NativeCLITextValue.escaped(unavailableReason) + "\n" }
        let imported = "Imported \(NativeCLITextValue.quoted(displayName ?? "")) (\(id ?? "")).\n"
        return imported + (warning.map { NativeCLITextValue.escaped($0) + "\n" } ?? "")
    }

    static func run(_ inputs: FirstRunImport.Inputs, libraryRoot: URL,
                    helper: URL = HvfMediaImportHelper.bundled) -> Self {
        Self(FirstRunImportWorker.run(inputs, libraryRoot: libraryRoot, snapshotHelper: helper) { stage in
            NativeCLI.write(stage.label + "\n", to: .standardError)
        }, linux: inputs.linux)
    }

    init(_ result: FirstRunImportResult, linux: Bool = false) {
        schema = linux ? "bridgevm.app-import-linux.v1" : "bridgevm.app-import-windows.v1"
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
        warning = linux ? nil : saved.flatMap { HvfWindowsImportNotice.read(bundlePath: $0.bundlePath) }
    }
}
