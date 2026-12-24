import AppKit
import SwiftUI
import XCTest
@testable import BridgeVMControl

/// The import page asked for the disk, a UEFI variables file and a TPM folder at once. Installed
/// SwiftUI bindings only; the window is deferred and never shown.
@MainActor
final class FirstRunImportOptionalFilesTests: XCTestCase {
    private typealias UI = FirstRunOptionalRecoveryFixture

    func testOptionalRowsStartCollapsedAndOpenForAChosenPath() async throws {
        // Name and disk; then UEFI variables and TPM folder; then the two TPM recovery files.
        for (draft, fields) in [(NewVMDraft(kind: .importDisk), ["e.g. Windows 11", "File path"]),
            (NewVMDraft(kind: .importDisk, originalVMFilesOpened: true), ["e.g. Windows 11", "File path", "File path", "Folder path"]),
            (NewVMDraft(kind: .importDisk, varsPath: "/owned/vars.fd"), ["e.g. Windows 11", "File path", "File path", "Folder path"]),
            (NewVMDraft(kind: .importDisk, vtpmPath: "/owned/tpm"), ["e.g. Windows 11", "File path", "File path", "Folder path", "File path", "File path"])] {
            try await page(draft) { host in
                XCTAssertEqual(UI.fields(host).map { $0.placeholderString ?? "" }, fields, "\(draft)")
            }
        }
    }

    /// A chosen UEFI or TPM path keeps the group open, so no file the import uses is hidden, and
    /// clearing that field does not close the group under the pointer.
    func testGroupHoldingAChosenFileStaysOpen() {
        var draft = NewVMDraft(kind: .importDisk, varsPath: "/owned/vars.fd")
        draft.showsOriginalVMFiles.toggle()
        XCTAssertTrue(draft.showsOriginalVMFiles)
        draft.varsPath = ""
        XCTAssertTrue(draft.showsOriginalVMFiles)
        draft.showsOriginalVMFiles.toggle()
        XCTAssertFalse(draft.showsOriginalVMFiles, "an empty group closes")
    }

    private func page(_ draft: NewVMDraft, size: NSSize = NSSize(width: 900, height: 850),
                      _ body: (NSView) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryModel(rootURL: root, migrateLegacy: false, startsModelsAutomatically: false)
        let host = NSHostingView(rootView: UI.Form(library: library, draft: draft))
        host.appearance = NSAppearance(named: .aqua)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        await UI.settle(host)
        try await body(host)
    }
}
