import AppKit
import SwiftUI
import XCTest
@testable import BridgeVMControl

/// The import page asked for the disk, a UEFI variables file and a TPM folder at once. Installed
/// SwiftUI bindings only; the window is deferred and never shown.
@MainActor
final class FirstRunImportOptionalFilesTests: XCTestCase {
    private typealias UI = FirstRunOptionalRecoveryFixture

    func testLinuxOffersAnOptionalVariablesFileAfterChoosingADisk() async throws {
        var draft = NewVMDraft(kind: .linux)
        try await page(draft) { host in
            XCTAssertEqual(UI.fields(host).filter { $0.placeholderString == "File path" }.count, 1)
        }
        draft.diskPath = "Linux.raw"
        try await page(draft) { host in
            XCTAssertEqual(UI.fields(host).filter { $0.placeholderString == "File path" }.count, 2)
        }
    }

    func testLinuxImportsOnlyTheChosenMatchingVariablesFile() async throws {
        let fixture = try FirstRunImportTransactionFixture()
        defer { fixture.remove() }
        var draft = NewVMDraft.new(.linux, file: fixture.disk)
        draft.name = "imported"
        XCTAssertEqual(draft.importInputs?.varsPath, "", "do not pick a nearby vars.fd automatically")
        let wrong = fixture.root.appendingPathComponent("short.fd")
        try Data([1]).write(to: wrong)
        draft.linuxVarsPath = wrong.path
        let problem = try XCTUnwrap(FirstRunImport.validate(XCTUnwrap(draft.importInputs)))
        XCTAssertTrue(problem.description.contains("64 MiB"))
        draft.linuxVarsPath = fixture.vars.path
        let inputs = try XCTUnwrap(draft.importInputs)
        XCTAssertNil(inputs.vtpmStateDir)
        let result = await Task.detached {
            FirstRunImportWorker.run(inputs, libraryRoot: fixture.library, snapshotHelper: HvfMediaImportTestSupport.helper)
        }.value
        guard case .committed(let vm) = result else { return XCTFail("\(result)") }
        XCTAssertTrue(vm.isLinux)
        try fixture.assertPersisted()

        let iso = fixture.root.appendingPathComponent("installer.iso")
        try (Data(count: 0x8001) + Data("CD001".utf8)).write(to: iso)
        draft.diskPath = iso.path
        XCTAssertTrue(draft.isInstallerISO)
        XCTAssertFalse(draft.importsLinuxDisk)
        XCTAssertEqual(draft.importInputs?.varsPath, "")
    }

    func testReplacingALinuxDiskWithAnInstallerRequiresReselection() throws {
        let fixture = try FirstRunImportTransactionFixture()
        defer { fixture.remove() }
        var draft = NewVMDraft.new(.linux, file: fixture.disk)
        draft.name = "imported"
        draft.linuxVarsPath = fixture.vars.path
        let disk = try XCTUnwrap(draft.importInputs)
        let installer = Data(count: 0x8001) + Data("CD001".utf8)
        try installer.write(to: fixture.disk, options: .atomic)
        XCTAssertTrue(FirstRunImport.validate(disk)?.description.contains("choose the file again") == true)
        let result = FirstRunImportWorker.run(disk, libraryRoot: fixture.library, snapshotHelper: HvfMediaImportTestSupport.helper)
        guard case .failed = result else { return XCTFail("The selected disk was replaced with an installer") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.entry.path))
        draft.diskPath = fixture.disk.path
        XCTAssertFalse(draft.ready)
        XCTAssertEqual(draft.linuxVarsPath, "")
        draft.linuxISO = .init()
        let iso = try XCTUnwrap(draft.importInputs)
        XCTAssertNil(FirstRunImport.validate(iso))
        try Data([1, 2, 3, 4]).write(to: fixture.disk, options: .atomic)
        XCTAssertNotNil(FirstRunImport.validate(iso), "The installer is now a disk")
    }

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
