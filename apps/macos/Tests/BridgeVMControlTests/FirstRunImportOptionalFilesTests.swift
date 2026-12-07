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
        for (draft, fields) in [(FirstRunFormDraft(), ["VM name", "File path"]),
            (FirstRunFormDraft(originalVMFilesOpened: true), ["VM name", "File path", "File path", "Folder path"]),
            (FirstRunFormDraft(varsPath: "/owned/vars.fd"), ["VM name", "File path", "File path", "Folder path"]),
            (FirstRunFormDraft(vtpmPath: "/owned/tpm"), ["VM name", "File path", "File path", "Folder path", "File path", "File path"])] {
            try await page(draft) { host in
                XCTAssertEqual(UI.fields(host).map { $0.placeholderString ?? "" }, fields, "\(draft)")
            }
        }
    }

    /// A chosen UEFI or TPM path keeps the group open, so no file the import uses is hidden, and
    /// clearing that field does not close the group under the pointer.
    func testGroupHoldingAChosenFileStaysOpen() {
        var draft = FirstRunFormDraft(varsPath: "/owned/vars.fd")
        draft.showsOriginalVMFiles.toggle()
        XCTAssertTrue(draft.showsOriginalVMFiles)
        draft.varsPath = ""
        XCTAssertTrue(draft.showsOriginalVMFiles)
        draft.showsOriginalVMFiles.toggle()
        XCTAssertFalse(draft.showsOriginalVMFiles, "an empty group closes")
    }

    /// Opt-in: BRIDGEVM_IMPORT_PAGE_OUTPUT=/absolute/new/directory writes PNGs of the page.
    func testOffscreenImportPageCaptures() async throws {
        guard let output = ProcessInfo.processInfo.environment["BRIDGEVM_IMPORT_PAGE_OUTPUT"] else {
            throw XCTSkip("Opt-in offscreen import page capture")
        }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let capture = try HvfAppUICapture(output: URL(fileURLWithPath: output, isDirectory: true))
        let disk = "/Users/me/VMs/Windows 11.qcow2"
        for (name, draft) in [("import-new", FirstRunFormDraft()), ("import-disk", FirstRunFormDraft(diskPath: disk)),
            ("import-original-vm-files", FirstRunFormDraft(diskPath: disk, varsPath: "/Users/me/VMs/efi_vars.fd",
                vtpmPath: "/Users/me/VMs/tpm"))] {
            try await page(draft, size: NSSize(width: 1080, height: 860)) { host in
                try await Task.sleep(nanoseconds: 300_000_000)
                try capture.capture(host, name: name)
            }
        }
    }

    private func page(_ draft: FirstRunFormDraft, size: NSSize = NSSize(width: 900, height: 850),
                      _ body: (NSView) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryModel(rootURL: root, migrateLegacy: false, startsModelsAutomatically: false)
        let host = NSHostingView(rootView: UI.WindowDraft(library: library, draft: draft)
            .groupBoxStyle(LibraryGroupBoxStyle()))
        host.appearance = NSAppearance(named: .aqua)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        await UI.settle(host)
        try await body(host)
    }
}
