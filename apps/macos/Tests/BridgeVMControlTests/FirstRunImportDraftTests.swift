import SwiftUI
import XCTest
@testable import BridgeVMControl

@MainActor final class FirstRunImportDraftTests: XCTestCase {
    func testEditedNamesStayOnRetryEvenWhenTheyMatchGuestSuggestions() throws {
        for name in ["Windows 11", "Linux"] {
            var draft = NewVMDraft(kind: .importDisk, windowsDisk: "Windows.raw")
            draft.name = name
            var progress = FirstRunImportProgress()
            _ = progress.begin(displayName: name, draft: draft)
            progress.finish(error: "Copy interrupted")
            var retry = try XCTUnwrap(progress.retryDraft)
            retry.kind = .linux
            XCTAssertEqual(retry.name, name)
            retry.kind = .importDisk
            XCTAssertEqual(retry.importInputs?.displayName, name)
            retry.name = ""
            retry.kind = .installWindows
            retry.kind = .importDisk
            XCTAssertEqual(retry.hint, "Enter a name to create this VM.")
        }
    }

    func testSavedImportWithBootNoticeExplainsHowToImportAnotherVM() {
        let fixture = HvfWindowsInstallStoreFixture()
        defer { fixture.clean() }
        let library = fixture.library()
        var saved = fixture.config("windows-11")
        saved.installPending = false
        library.firstRunImport.finish(error: HvfWindowsImportNotice.noESP, publishedConfig: saved, savedWithNotice: true)
        var body = ""
        dump(FirstRunImportStatusView(library: library, editAction: {}, newAction: {}).body, to: &body)
        XCTAssertTrue(body.contains("To import another VM, give it a different name."))
    }

    func testExplicitCancelOffersTheSubmittedDraftWithoutReopeningIt() throws {
        let fixture = HvfWindowsInstallStoreFixture()
        defer { fixture.clean() }
        let library = fixture.library()
        var window = LibraryWindowPresentation()
        let binding = Binding(get: { window }, set: { window = $0 })
        for kind in [NewVMDraft.Kind.importDisk, .linux] {
            var draft = NewVMDraft.new(kind, file: fixture.root.appendingPathComponent("원본.raw"))
            draft.name = "업무용"
            draft.storageDir = fixture.root
            draft.network = false
            draft.shareFolder = false
            draft.shareClipboard = false
            draft.memMiB = 4096
            draft.cpuCount = 2
            if kind == .importDisk { draft.showsOriginalVMFiles = true }
            if kind == .linux { draft.linuxVarsPath = fixture.root.appendingPathComponent("vars.fd").path }
            library.selectedID = LibraryModel.firstRunImportSelectionID
            let id = library.firstRunImport.begin(displayName: draft.name, draft: draft)
            library.firstRunImport.advance(.copying, operation: id)
            window.newVM()
            window.sheet = nil
            library.firstRunImport.cancelHandle?.cancel()
            XCTAssertNil(library.finishFirstRunImport(.cancelled, adopt: nil))
            XCTAssertNil(library.firstRunImportError)
            XCTAssertNil(window.sheet)
            XCTAssertFalse(library.firstRunImportBusy)
            let view = FirstRunView(library: library)
            var body = ""
            dump(FirstRunImportStatusView(library: library, editAction: {}, newAction: {}).body, to: &body)
            for label in ["Import canceled", "Edit Import…", "Get Started"] { XCTAssertTrue(body.contains(label)) }
            view.editImport(in: binding)
            XCTAssertEqual(window.sheet, .create)
            XCTAssertEqual(window.newVMDraft.importInputs, draft.importInputs)
            XCTAssertEqual(window.newVMDraft.showsOriginalVMFiles, draft.showsOriginalVMFiles)
            XCTAssertTrue(library.discardFirstRunImportFailure())
            XCTAssertNil(library.firstRunImport.retryDraft)
        }
    }

    func testCancelWithoutDraftLeavesSelectionAndHonorsPendingQuit() {
        let fixture = HvfWindowsInstallStoreFixture()
        defer { fixture.clean() }
        let library = fixture.library()
        library.selectedID = "other"
        var quit = false
        library.quitAfterVMPreparation = .init(confirmed: true, onSuccess: { quit = true })
        _ = library.firstRunImport.begin()
        XCTAssertNil(library.finishFirstRunImport(.cancelled, adopt: nil))
        XCTAssertTrue(quit)
        XCTAssertNil(library.firstRunImport.cancelledDraft)
        XCTAssertEqual(library.selectedID, "other")
    }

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
