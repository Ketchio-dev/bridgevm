import SwiftUI
import XCTest
@testable import BridgeVMControl

@MainActor
final class FirstRunImportNavigationTests: XCTestCase {
    private let importSelection = LibraryModel.firstRunImportSelectionID

    func testReloadPreservesImportSelectionWithAnotherVM() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = VMConfig(id: "existing", name: "Existing", displayName: "Existing",
            backendKind: "hvf-engine", bootMode: "windows-hvf",
            bundlePath: root.appendingPathComponent("existing/bundle.vmbridge").path,
            runnerPath: "", launchSpecPath: "", handoffPath: "", sshKeyPath: "",
            sshUser: "", leasesPath: "", guestName: "existing", displayWidth: 1280, displayHeight: 800)
        XCTAssertTrue(VMLibrary.save(config, rootURL: root))
        let library = LibraryModel(rootURL: root, migrateLegacy: false,
            modelFactory: { ControlModel(config: $0, startsAutomatically: false) })
        library.selectedID = importSelection

        library.reload()

        XCTAssertEqual(library.vms.map(\.slug), [config.slug])
        XCTAssertEqual(library.selectedID, importSelection)
    }

    func testReloadKeepsEmptyLibraryImportDestination() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryModel(rootURL: root, migrateLegacy: false)
        library.selectedID = importSelection

        library.reload()

        XCTAssertTrue(library.vms.isEmpty)
        XCTAssertEqual(library.selectedID, importSelection)
    }

    /// After one failed import, the sidebar's Virtual machines button returns to Get Started and
    /// the next import form starts without the old error.
    func testOverviewAfterFailedImportReturnsToGetStartedWithoutTheOldError() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryModel(rootURL: root, migrateLegacy: false)
        var window = LibraryWindowPresentation()
        let binding = Binding(get: { window }, set: { window = $0 })
        FirstRunView(library: library).choose(.importDisk, file: nil, in: binding)
        XCTAssertEqual(window.sheet, .create)
        window.sheet = nil
        library.selectedID = importSelection
        let failure = "Owned import failure"
        let inputs = FirstRunImport.Inputs(displayName: "Owned", diskPath: root.path, memMiB: 4096, cpuCount: 2)
        let returned = await library.importExistingHvfVM(inputs, worker: { _, _, _, _ in .failed(failure) })
        XCTAssertEqual(returned, failure)

        LibrarySidebar(library: library).showOverview()

        XCTAssertNil(library.selectedID)
        XCTAssertNil(library.firstRunImportError)
        XCTAssertEqual(values(FirstRunWelcomeView.self, in: FirstRunView(library: library).body).count, 1)
        FirstRunView(library: library).choose(.importDisk, file: nil, in: binding)
        XCTAssertEqual(window.newVMDraft.kind, .importDisk)
        XCTAssertNil(library.firstRunImportError)
    }

    func testLeavingImportDuringCopyOrSaveDoesNotHideTheRetryAction() async throws {
        let fixture = HvfWindowsInstallStoreFixture()
        defer { fixture.clean() }
        var other = fixture.config("other"), saved = fixture.config("imported")
        other.installPending = false
        saved.installPending = false
        XCTAssertTrue(VMLibrary.save(other, rootURL: fixture.root))
        let library = LibraryModel(rootURL: fixture.root, migrateLegacy: false, startsModelsAutomatically: false)
        for stage in [FirstRunImportStage.copying, .saving] {
            library.selectedID = importSelection
            let operation = library.firstRunImport.begin()
            library.firstRunImport.advance(stage, operation: operation)
            library.selectedID = other.slug
            let copying = stage == .copying
            if !copying { XCTAssertTrue(VMLibrary.save(saved, rootURL: fixture.root)) }
            _ = library.finishFirstRunImport(copying ? .failed("Copy interrupted") : .committed(saved), adopt: { _ in false })
            XCTAssertEqual(library.selectedID, importSelection)
            let view = try XCTUnwrap(values(FirstRunView.self, in: LibraryDetailView(library: library).body).first)
            let status = try XCTUnwrap(values(FirstRunImportStatusView.self, in: view.body).first)
            var body = ""
            dump(status.body, to: &body)
            XCTAssertTrue(body.contains(copying ? "Change and Try Again…" : "Open Saved VM"))
        }
        library.selectedID = other.slug
        _ = await library.recoverPublishedFirstRunImport { _, _ in nil }
        XCTAssertEqual(library.selectedID, importSelection, "Keep Open Saved VM reachable after a failed read-back")
        XCTAssertEqual(library.firstRunImport.publishedConfig, saved)
        let recovery = await library.recoverPublishedFirstRunImport()
        XCTAssertNil(recovery)
        XCTAssertEqual(library.selectedID, saved.slug)
    }

    private func values<T>(_ type: T.Type, in value: Any) -> [T] {
        if let typed = value as? T { return [typed] }
        let mirror = Mirror(reflecting: value)
        guard mirror.displayStyle != .class else { return [] }
        return mirror.children.flatMap { values(type, in: $0.value) }
    }
}
