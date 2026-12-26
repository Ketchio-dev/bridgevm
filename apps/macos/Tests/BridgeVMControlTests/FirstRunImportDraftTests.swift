import SwiftUI
import XCTest
@testable import BridgeVMControl

@MainActor final class FirstRunImportDraftTests: XCTestCase {
    func testCancellingAnotherNewVMDoesNotReplaceTheFailedImport() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        var window = LibraryWindowPresentation()
        let binding = Binding(get: { window }, set: { window = $0 })
        for kind in [NewVMDraft.Kind.importDisk, .linux] {
            window.newVM(kind, file: fixture.root.appendingPathComponent("original.raw"))
            window.newVMDraft.name = "Work"
            window.newVMDraft.cpuCount = 2
            window.newVMDraft.memMiB = 4096
            window.newVMDraft.network = false
            window.newVMDraft.storageDir = fixture.root
            window.newVMDraft.diskGiB = 128
            let inputs = try XCTUnwrap(window.newVMDraft.importInputs)
            library.selectedID = LibraryModel.firstRunImportSelectionID
            window.sheet = nil
            _ = await library.importExistingHvfVM(inputs, draft: window.newVMDraft, worker: { _, _, _, _ in .failed("Copy interrupted") })
            window.newVM()
            window.newVMDraft.kind = kind == .linux ? .importDisk : .linux
            window.newVMDraft.diskPath = fixture.root.appendingPathComponent("different.raw").path
            window.sheet = nil // Cancel the unrelated New VM sheet.
            FirstRunView(library: library).editImport(in: binding)
            XCTAssertEqual(window.sheet, .create)
            XCTAssertEqual(window.newVMDraft.importInputs, inputs)
            XCTAssertEqual(library.selectedID, LibraryModel.firstRunImportSelectionID)
        }
    }
}
