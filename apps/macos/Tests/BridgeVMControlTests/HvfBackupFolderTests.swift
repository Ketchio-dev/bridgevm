import SwiftUI
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfBackupFolderTests: XCTestCase {
    func testChoosingASnapshotKeepsTheNewNameAndLocationAndDropsEarlierBootFiles() throws {
        let assets = try LibraryMoveSelectionAssets()
        let source = try assets.configuration("original", kind: "hvf-engine")
        let machine = try XCTUnwrap(HvfEngineConfig.libraryVM(source, rootURL: assets.libraryRoot))
        let disk = URL(fileURLWithPath: source.bundlePath).appendingPathComponent("metadata/snapshots/test.snapshot")
        let entry = HvfWindowsSnapshotStore.Entry(url: disk, date: Date(), name: "설정 완료")
        // The name field writes back its current value when the sheet opens.
        var untouched = NewVMDraft()
        let library = LibraryModel(rootURL: assets.libraryRoot, migrateLegacy: false, startsModelsAutomatically: false)
        let sheet = CreateVMSheet(library: library, draft: Binding(get: { untouched }, set: { untouched = $0 }))
        sheet.nameField.wrappedValue = untouched.name
        untouched.useSnapshot(entry, of: machine)
        XCTAssertEqual(untouched.name, source.name + " Copy")
        var draft = NewVMDraft.new(.importDisk, file: nil)
        draft.varsPath = "/previous/vars.fd"
        draft.vtpmPath = "/previous/tpm"
        draft.name = "개발 VM"
        draft.storageDir = assets.libraryRoot
        draft.useSnapshot(entry, of: machine)
        let inputs = try XCTUnwrap(draft.importInputs)
        XCTAssertEqual(inputs.displayName, "개발 VM")
        XCTAssertEqual(inputs.storageDir, assets.libraryRoot)
        XCTAssertEqual(inputs.diskPath, disk.path)
        XCTAssertEqual(inputs.varsPath, "")
        XCTAssertNil(inputs.vtpmStateDir)
        XCTAssertFalse(inputs.shareFolder || inputs.shareClipboard || inputs.networkEnabled)
        XCTAssertEqual(draft.selectedSnapshot?.name, "설정 완료")
    }

    func testNewVMWaitsForSettingsThenImportsTheSnapshotWithoutSharingTheSource() throws {
        let assets = try LibraryMoveSelectionAssets()
        let source = try assets.configuration("original", kind: "hvf-engine")
        let machine = try XCTUnwrap(HvfEngineConfig.libraryVM(source, rootURL: assets.libraryRoot))
        let folder = URL(fileURLWithPath: source.bundlePath)
        let saved = HvfWindowsSnapshotStore.directory(bundle: folder).appendingPathComponent("20261206-095806.snapshot")
        try FileManager.default.createDirectory(at: saved.deletingLastPathComponent(), withIntermediateDirectories: true)
        let vars = try FileHandle(forWritingTo: URL(fileURLWithPath: machine.uefiVarsPath))
        try vars.truncate(atOffset: VMLibrary.windowsHVFVarsBytes)
        try vars.close()
        try HvfMediaImportHelper.invoke(assets.helper, arguments: [
            "export", machine.targetDiskPath, machine.uefiVarsPath, saved.path, "original"
        ])
        try HvfWindowsSnapshotStore.rename(saved, to: "수정 전", bundle: folder)
        let entry = try XCTUnwrap(HvfWindowsSnapshotStore.list(bundle: folder).first)
        let requests = LibraryWindowRequests()
        var presentation = LibraryWindowPresentation()
        let window = NSWindow()
        presentation.sheetChanged(Notification(name: NSWindow.willBeginSheetNotification, object: window), on: window)
        requests.requestedDraft = .fromSnapshot(entry, of: machine)
        requests.take(into: &presentation)
        XCTAssertNil(presentation.sheet)
        presentation.sheetChanged(Notification(name: NSWindow.didEndSheetNotification, object: window), on: window)
        requests.take(into: &presentation)
        XCTAssertNil(requests.requestedDraft)
        XCTAssertEqual(presentation.sheet, .create)
        var draft = presentation.newVMDraft
        XCTAssertEqual(draft.selectedSnapshot?.name, "수정 전")
        XCTAssertEqual(draft.name, source.name + " Copy")
        draft.usedSlugs = [VMLibrary.registrationSlug(for: draft.name)]
        XCTAssertEqual(draft.name, source.name + " Copy 2")
        draft.name = "copy"
        let inputs = try XCTUnwrap(draft.importInputs)
        XCTAssertFalse(inputs.shareFolder || inputs.shareClipboard || inputs.networkEnabled)
        XCTAssertNil(inputs.vtpmStateDir)
        try Data("later".utf8).write(to: URL(fileURLWithPath: machine.targetDiskPath))
        guard case let .committed(copy) = FirstRunImportWorker.run(inputs, libraryRoot: assets.libraryRoot, snapshotHelper: assets.helper)
        else { return XCTFail("The snapshot should import directly.") }
        let disk = URL(fileURLWithPath: try XCTUnwrap(copy.diskPath))
        XCTAssertEqual(try Data(contentsOf: disk), assets.diskBytes)
        try Data("changed".utf8).write(to: disk)
        try HvfMediaImportHelper.invoke(assets.helper, arguments: ["verify", saved.path])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: machine.targetDiskPath)), Data("later".utf8))
        draft.typedWindowsDisk = machine.targetDiskPath
        XCTAssertNil(draft.selectedSnapshot)
    }

    func testDropAndChooserUseBothFilesAndCheckTheCopyBeforeAddingIt() throws {
        let f = try FirstRunImportTransactionFixture(); defer { f.remove() }
        let backup = f.root.appendingPathComponent("작업 복사본.snapshot", isDirectory: true)
        let helper = HvfMediaImportTestSupport.helper
        try HvfMediaImportHelper.invoke(helper, arguments: ["export", f.disk.path, f.vars.path, backup.path, "old"])
        var draft = NewVMDraft.new(.importDisk, file: nil)
        let binding = Binding(get: { draft.selectedWindowsDisk }, set: { draft.selectedWindowsDisk = $0 })
        XCTAssertTrue(LibraryFileField.selectDrop([backup], directory: false, backup: true, path: binding))
        XCTAssertFalse(LibraryFileField.selectDrop([backup], directory: false, path: binding))
        XCTAssertFalse(LibraryFileField.selectDrop([f.root], directory: false, backup: true, path: binding))
        XCTAssertEqual(draft.diskPath, backup.path)
        XCTAssertNil(NewVMDraft.Kind.installWindows.droppedFile([backup]))
        XCTAssertEqual(NewVMDraft.Kind.importDisk.droppedFile([backup]), backup)
        XCTAssertEqual(NewVMDraft.Kind.linux.droppedFile([backup]), backup)
        let panel = SelectionPanelStub()
        LibraryFileField.choose(with: panel, directory: false, backup: true, path: binding)
        XCTAssertTrue(panel.canChooseDirectories && panel.canChooseFiles)
        panel.url = backup; panel.complete(.OK)
        draft.name = "imported"
        var inputs = try XCTUnwrap(draft.importInputs)
        inputs.varsPath = f.vars.path
        XCTAssertTrue(FirstRunImport.validate(inputs)?.description.contains("already includes") == true)
        inputs.varsPath = ""
        guard case let .committed(config) = FirstRunImportWorker.run(inputs, libraryRoot: f.library, snapshotHelper: helper) else {
            return XCTFail("expected a saved independent copy")
        }
        XCTAssertFalse(config.isLinux)
        let original = backup.appendingPathComponent("disk.raw")
        try Data([4, 3, 2, 1]).write(to: original)
        try f.assertPersisted()
        let options = try NativeCLIOptions.parse(arguments: ["import-linux", "Linux", "--disk", backup.path])
        guard case let .importDisk(linux) = options.command else { return XCTFail("wrong command") }
        func run() -> NativeCLIImportDisk { NativeCLIImportDisk.run(linux, libraryRoot: f.library, helper: helper) }
        let refused = run()
        XCTAssertFalse(refused.complete)
        XCTAssertTrue(refused.text.contains("failed verification"), refused.text)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.library.appendingPathComponent("linux").path))
        try Data(contentsOf: f.disk).write(to: original)
        let result = run()
        let saved = try NativeLibraryReader.readConfig(rootURL: f.library, id: XCTUnwrap(result.id, result.text))
        XCTAssertTrue(saved.isLinux)
        XCTAssertNil(saved.isoPath)
        let layout = FirstRunImport.BundleLayout(bundleURL: URL(fileURLWithPath: saved.bundlePath))
        XCTAssertEqual(try Data(contentsOf: layout.varsURL), try Data(contentsOf: f.vars))
        try HvfMediaImportHelper.invoke(helper, arguments: ["verify", backup.path])
    }

    func testAnIncompleteBackupDoesNotSelectOtherFilesOrChangeLooseDiskImport() throws {
        let f = try FirstRunImportTransactionFixture(); defer { f.remove() }
        let manifest = f.root.appendingPathComponent("manifest.json")
        try Data("broken".utf8).write(to: manifest)
        var inputs = f.inputs()
        inputs.varsPath = ""
        XCTAssertNil(FirstRunImport.validate(inputs), "an explicitly selected disk does not opt into adjacent files")
        inputs.diskPath = f.root.path
        let result = NativeCLIImportDisk.run(inputs, libraryRoot: f.library, helper: HvfMediaImportTestSupport.helper)
        XCTAssertFalse(result.complete)
        XCTAssertTrue(result.text.contains("failed verification"), result.text)
        try FileManager.default.removeItem(at: manifest)
        XCTAssertNotNil(FirstRunImport.validate(inputs))
        try FileManager.default.createSymbolicLink(at: manifest, withDestinationURL: f.vars)
        XCTAssertNotNil(FirstRunImport.validate(inputs))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.entry.path))
        try f.assertSources()
    }
}
