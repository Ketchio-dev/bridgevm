import Foundation
@testable import BridgeVMControl

@MainActor
final class LibraryStartupFixture {
    let recovery: LibraryStartupRecoveryFixture
    let library: NativeRuntimeLibraryHandle
    let owner: NativeRuntimeOwner
    private(set) var model: LibraryModel?
    private(set) var publications = 0
    private(set) var closes = 0

    init() throws {
        recovery = try LibraryStartupRecoveryFixture()
        library = try NativeRuntimeLibraryHandle.open(rootURL: recovery.library, create: false)
        owner = try NativeRuntimeOwner(library: library)
    }
    func coordinator(probe: LibraryStartupProbe) -> LibraryStartupCoordinator {
        let root = recovery.library
        return LibraryStartupCoordinator(scan: { try probe.scan(rootURL: root) },
            validateOwner: { try self.owner.validateCurrentOwnership() }, publish: { scan in
                self.publications += 1
                let model = LibraryModel(rootURL: root, migrateLegacy: false, initialScan: scan, startsModelsAutomatically: false)
                self.model = model
                return model
            }, closeOwner: { self.closes += 1; self.owner.close() })
    }
    var folder: NativeRuntimeSocketFolder? { try? .init(library: library.identity, create: false) }
    func clean() {
        owner.close()
        if let folder { try? FileManager.default.removeItem(atPath: folder.path) }
        recovery.clean()
    }
}
