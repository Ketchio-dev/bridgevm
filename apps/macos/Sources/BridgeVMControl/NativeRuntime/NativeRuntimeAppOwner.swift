import Darwin
import Foundation
import AppKit

/// Ordinary app admission precedes App.main and all library model effects.
@MainActor
final class NativeRuntimeAppOwner {
    private(set) static var prepared: NativeRuntimeAppOwner?
    private let owner: NativeRuntimeOwner
    private let options: BridgeVMControlLaunchOptions
    private var library: LibraryModel?
    private var startup: LibraryStartupCoordinator?
    private lazy var handlers = NativeRuntimeAppHandlers(appInstanceID: UUID().uuidString,
        validateOwner: { [owner] in try owner.validateCurrentOwnership() }, library: { [weak self] in self?.library })

    private init(options: BridgeVMControlLaunchOptions) throws {
        self.options = options
        owner = try NativeRuntimeOwner(library: .open(rootURL: options.e2eLibraryRoot ?? VMLibrary.root, create: true))
    }

    static func prepareOrExit(arguments: [String]) {
        ControlAutoStart.skipAtLaunch = NSEvent.modifierFlags.contains(.option)
        ControlCommandDispatch.validateOrExit(arguments: arguments)
        do {
            let instance = try NativeRuntimeAppOwner(options: BridgeVMControlLaunchOptions.parse(arguments: arguments))
            let handlers = instance.handlers
            try instance.owner.start { try await handlers.answer($0, expires: $1) }
            prepared = instance
        } catch {
            let code = (error as? NativeRuntimeError).map { " (\($0.rawValue))" } ?? ""
            FileHandle.standardError.write(Data("BridgeVM: \(error.localizedDescription)\(code)\n".utf8))
            exit(1)
        }
    }

    func libraryStartup() -> LibraryStartupCoordinator {
        if let startup { return startup }
        let rootURL = URL(fileURLWithPath: owner.library.identity.canonicalPath), owner = owner, options = options
        let migrate = BridgeVMControlLaunchPolicy.shouldMigrateLegacy(options: options)
        let skipAutoStart = ControlAutoStart.skipAtLaunch
        let startup = LibraryStartupCoordinator(scan: {
            LibraryInitialScan.perform(rootURL: rootURL, migrateLegacy: migrate)
        }, validateOwner: { try owner.validateCurrentOwnership() }, publish: { [self] scan in
            let model = LibraryModel(rootURL: rootURL, e2eUnattendedPath: options.e2eUnattendedPath?.path,
                e2eHostDiagnosticStopAdmitted: options.admitsHostDiagnosticStop, initialScan: scan)
            library = model
            Task {
                await ControlAutoStart.launch(model, optionHeld: skipAutoStart)
                HvfOpenFilesAtLaunch.libraryDidStart()
            }
            return model
        }, closeOwner: { owner.close() })
        self.startup = startup
        return startup
    }

    /// The library's VM sessions: those a quit must stop first, and where opened files go; none
    /// before the library model exists.
    static var retainedLibrary: LibraryModel? { prepared?.library }
    static var sessions: [HvfEngineSession] { retainedLibrary?.appRuntimeSessions() ?? [] }
    static var terminationSessions: [ControlAppTerminationSession] { retainedLibrary?.appTerminationSessions() ?? [] }

    static func shutdown() {
        if let startup = prepared?.startup { startup.close() }
        else { prepared?.owner.close() }
        prepared = nil
    }
}
