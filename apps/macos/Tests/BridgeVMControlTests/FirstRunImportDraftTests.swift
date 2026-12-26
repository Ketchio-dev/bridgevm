import SwiftUI
import XCTest
@testable import BridgeVMControl

@MainActor final class FirstRunImportDraftTests: XCTestCase {
    func testReplacingWindowsDiskOnRetryClearsOnlyItsOriginalVMFiles() throws {
        var draft = NewVMDraft(kind: .importDisk, varsPath: "A.fd", vtpmPath: "A-state", shareFolder: false)
        draft.vtpmPackagePath = "A-package"
        draft.vtpmCodePath = "A-code"
        draft.diskPath = "A.raw"
        let original = try XCTUnwrap(draft.importInputs)
        XCTAssertEqual(original.varsPath, "A.fd")
        XCTAssertEqual(original.vtpmStateDir, "A-state")
        XCTAssertEqual(original.vtpmRecoveryPackagePath, "A-package")
        XCTAssertEqual(original.vtpmRecoveryCodePath, "A-code")
        var progress = FirstRunImportProgress()
        _ = progress.begin(draft: draft)
        progress.finish(error: "Copy interrupted")
        var retry = try XCTUnwrap(progress.retryDraft)
        retry.kind = .linux
        retry.kind = .importDisk
        retry.diskPath = "A.raw"
        XCTAssertEqual(retry.importInputs, original)
        retry.diskPath = "B.raw"
        let changed = try XCTUnwrap(retry.importInputs)
        XCTAssertEqual(changed.diskPath, "B.raw")
        XCTAssertFalse(changed.shareFolder)
        XCTAssertTrue(retry.showsOriginalVMFiles)
        XCTAssertTrue(retry.originalFilesCleared)
        XCTAssertFalse(retry.chooseWindowsDisk("B.raw"), "An existing notice shouldn’t consume another Create")
        XCTAssertEqual(changed.varsPath, "")
        XCTAssertNil(changed.vtpmStateDir)
        XCTAssertNil(changed.vtpmRecoveryPackagePath)
        XCTAssertNil(changed.vtpmRecoveryCodePath)
        retry.vtpmPath = "B-state"
        retry.vtpmPath = ""
        XCTAssertFalse(retry.originalFilesCleared, "A deliberate edit acknowledges the warning")
        XCTAssertEqual(retry.vtpmPackagePath, "")
        XCTAssertEqual(retry.vtpmCodePath, "")
    }

    func testTypingAnInitialOrUnchangedDiskKeepsMatchingBootFiles() async throws {
        var draft = NewVMDraft(kind: .importDisk, varsPath: "A.fd", vtpmPath: "A-state")
        draft.vtpmPackagePath = "A-package"
        draft.vtpmCodePath = "A-code"
        let host = NSHostingView(rootView: NewVMImportFields(draft: Binding(get: { draft }, set: { draft = $0 })))
        host.frame = NSRect(x: 0, y: 0, width: 550, height: 800)
        await FirstRunOptionalRecoveryFixture.settle(host)
        let field = try XCTUnwrap(FirstRunOptionalRecoveryFixture.fields(host).first)
        for value in ["A", "A.", "A.raw"] { FirstRunOptionalRecoveryFixture.edit(field, to: value) }
        XCTAssertEqual(draft.diskPath, "A.raw")
        XCTAssertEqual(draft.importInputs?.varsPath, "A.fd")
        draft.diskPath = "A.raw"
        for value in ["", "A", "A.raw"] { FirstRunOptionalRecoveryFixture.edit(field, to: value) }
        XCTAssertEqual(draft.importInputs?.vtpmRecoveryPackagePath, "A-package")
        FirstRunOptionalRecoveryFixture.edit(field, to: "B.raw")
        XCTAssertEqual(draft.importInputs?.varsPath, "")
        XCTAssertNil(draft.importInputs?.vtpmStateDir)
        // A drop into a different field doesn't necessarily move keyboard focus first.
        let variables = try XCTUnwrap(FirstRunOptionalRecoveryFixture.fields(host).dropFirst().first)
        FirstRunOptionalRecoveryFixture.edit(variables, to: "B.fd")
        XCTAssertEqual(draft.importInputs?.varsPath, "B.fd")
        XCTAssertNil(draft.importInputs?.vtpmStateDir)
        draft.diskPath = "B.raw"
        XCTAssertEqual(draft.varsPath, "B.fd")
    }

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
