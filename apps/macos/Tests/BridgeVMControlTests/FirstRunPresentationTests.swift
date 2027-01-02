import SwiftUI
import XCTest
@testable import BridgeVMControl

@MainActor
final class FirstRunPresentationTests: XCTestCase {
    func testWelcomeCardsAcceptOneInstallerISOOrInstalledDisk() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let installer = root.appendingPathComponent("Windows ARM64.ISO")
        let disk = root.appendingPathComponent("installed Windows")
        for file in [installer, disk] { try Data([0]).write(to: file) }

        XCTAssertEqual(NewVMDraft.Kind.installWindows.droppedFile([installer]), installer)
        XCTAssertEqual(NewVMDraft.Kind.importDisk.droppedFile([disk]), disk)
        XCTAssertNil(NewVMDraft.Kind.importDisk.droppedFile([installer]))
        XCTAssertNil(NewVMDraft.Kind.installWindows.droppedFile([disk]))
        for file in [installer, disk] { XCTAssertEqual(NewVMDraft.Kind.linux.droppedFile([file]), file) }
        XCTAssertNil(NewVMDraft.Kind.importDisk.droppedFile([root]))
        XCTAssertNil(NewVMDraft.Kind.importDisk.droppedFile([disk, disk]))

        let install = try XCTUnwrap(NewVMDraft.Kind.importDisk.welcomeDrop([installer]))
        XCTAssertEqual(install.kind, .installWindows)
        XCTAssertEqual(install.file, installer)
        XCTAssertNil(NewVMDraft.Kind.installWindows.welcomeDrop([disk]), "not every file is a disk")
        try Data("vhdxfile".utf8).write(to: disk)
        let imported = try XCTUnwrap(NewVMDraft.Kind.installWindows.welcomeDrop([disk]))
        XCTAssertEqual(imported.kind, .importDisk)
        XCTAssertEqual(imported.file, disk)
        XCTAssertNil(NewVMDraft.Kind.importDisk.welcomeDrop([installer, disk]))
        XCTAssertEqual(NewVMDraft.Kind.linux.welcomeDrop([installer])?.kind, .linux)
    }

    /// An installer image not named .iso (the Create sheet also takes .img) goes to Install Windows, as
    /// the import check already knows it from its ISO 9660 descriptor.
    func testWelcomeRoutesAnInstallerImageByItsContent() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let image = root.appendingPathComponent("Win11_Arm64.img")
        var bytes = Data(count: 0x8006)
        bytes.replaceSubrange(0x8001..<0x8006, with: Data("CD001".utf8))
        try bytes.write(to: image)

        XCTAssertEqual(VMLibrary.windowsHVFImportError(targetDiskPath: image.path, varsPath: ""),
                       VMLibrary.installerISORefusal)
        XCTAssertEqual(NewVMDraft.Kind.installWindows.droppedFile([image]), image)
        XCTAssertNil(NewVMDraft.Kind.importDisk.droppedFile([image]))
    }

    func testEmptyLibraryOffersWelcomeWithoutImportStatus() throws {
        try withLibrary { library in
            let body = FirstRunView(library: library).body
            XCTAssertEqual(values(FirstRunWelcomeView.self, in: body).count, 1)
            XCTAssertTrue(values(FirstRunImportStatusView.self, in: body).isEmpty)
        }
    }

    /// A first-time user needs the installer before Install Windows can do anything.
    func testWelcomeLinksTheMicrosoftISODownload() throws {
        let welcome = FirstRunWelcomeView(choose: { _, _ in })
        let links = values(URL.self, in: welcome.choices)
        XCTAssertTrue(links.contains(CreateWindowsInstallFields.windowsISODownload), "\(links)")
    }

    func testAWelcomeChoiceOpensItsOwnBlankFormWithTheDroppedFile() throws {
        try withLibrary { library in
            var presentation = LibraryWindowPresentation()
            let binding = Binding(get: { presentation }, set: { presentation = $0 })
            presentation.newVMDraft.varsPath = "/earlier/vars.fd"
            let file = URL(fileURLWithPath: "/owned/file")
            for kind in NewVMDraft.Kind.allCases {
                presentation.sheet = nil
                FirstRunView(library: library).choose(kind, file: file, in: binding)
                XCTAssertEqual(presentation.sheet, .create)
                let draft = presentation.newVMDraft
                XCTAssertEqual(draft.kind, kind)
                XCTAssertEqual(kind == .installWindows ? draft.isoPath : draft.diskPath, file.path)
                XCTAssertEqual(draft.varsPath, "")
            }
            XCTAssertNil(library.selectedID)
            XCTAssertFalse(library.preparingNewVM || library.firstRunImportBusy)
        }
    }

    func testASecondWelcomeDropDoesNotReplaceAnOpenDraft() throws {
        try withLibrary { library in
            var window = LibraryWindowPresentation()
            let binding = Binding(get: { window }, set: { window = $0 })
            let welcome = FirstRunView(library: library)
            let name = "업무용 Windows 東京".decomposedStringWithCanonicalMapping
            let iso = URL(fileURLWithPath: "/fixture/설치.iso"), disk = URL(fileURLWithPath: "/fixture/원본.raw")
            for kind in [NewVMDraft.Kind.installWindows, .importDisk] {
                window.sheet = nil
                let installing = kind == .installWindows
                welcome.choose(kind, file: installing ? iso : disk, in: binding)
                window.newVMDraft.name = name
                welcome.choose(installing ? .importDisk : .installWindows, file: installing ? disk : iso, in: binding)
                let draft = window.newVMDraft
                XCTAssertEqual(draft.kind, kind)
                XCTAssertEqual(Array(draft.name.utf8), Array(name.utf8))
                XCTAssertEqual(installing ? draft.isoPath : draft.importInputs?.diskPath, installing ? iso.path : disk.path)
            }
        }
    }

    func testActiveImportStagesAlwaysKeepStatus() throws {
        try withLibrary { library in
            let operation = library.firstRunImport.begin()
            let stages: [FirstRunImportStage] = [.validating, .copying, .saving, .readingLibrary]
            for stage in stages {
                library.firstRunImport.advance(stage, operation: operation)
                XCTAssertNil(library.selectedID, "Busy state must preserve progress without a route sentinel")
                XCTAssertTrue(library.firstRunImportBusy)
                XCTAssertEqual(library.firstRunImport.stage, stage)
                assertImportPresentation(library)
            }
        }
    }

    func testFailedImportKeepsItsStatusOnlyWhileTheImportIsShown() throws {
        try withLibrary { library in
            library.selectedID = LibraryModel.firstRunImportSelectionID
            library.firstRunImport.finish(error: "Owned test validation refusal")
            XCTAssertFalse(library.firstRunImportBusy)
            assertImportPresentation(library)

            // An old error alone does not keep the import form in front of Get Started.
            library.selectedID = nil
            XCTAssertEqual(values(FirstRunWelcomeView.self, in: FirstRunView(library: library).body).count, 1)
        }
    }

    func testPublishedImportKeepsRecoveryStatus() throws {
        try withLibrary { library in
            let config = VMConfig(id: "owned-unadopted", name: "Owned unadopted", displayName: "Owned",
                backendKind: "hvf-engine", bootMode: "windows-hvf",
                bundlePath: library.rootURL.appendingPathComponent("uncreated.vmbridge").path,
                runnerPath: "", launchSpecPath: "", handoffPath: "", sshKeyPath: "", sshUser: "",
                leasesPath: "", guestName: "owned", displayWidth: 1280, displayHeight: 800)
            let warnings: [String?] = [nil, "Owned test read-back refusal"]
            for warning in warnings {
                library.firstRunImport.finish(error: warning, publishedConfig: config)
                XCTAssertNil(library.selectedID)
                XCTAssertFalse(library.firstRunImportBusy)
                assertImportPresentation(library)
            }
            library.firstRunImport.beginRecovery()
            XCTAssertTrue(library.firstRunImportBusy)
            assertImportPresentation(library)
        }
    }

    private func assertImportPresentation(_ library: LibraryModel,
        file: StaticString = #filePath, line: UInt = #line) {
        let body = FirstRunView(library: library).body
        XCTAssertTrue(values(FirstRunWelcomeView.self, in: body).isEmpty, file: file, line: line)
        let status = values(FirstRunImportStatusView.self, in: body)
        XCTAssertEqual(status.count, 1, file: file, line: line)
        XCTAssertTrue(status.first?.library === library, file: file, line: line)
    }

    // Inspect composed values only: no child body evaluation or class graph traversal.
    private func values<T>(_ type: T.Type, in value: Any) -> [T] {
        if let result = value as? T { return [result] }
        let mirror = Mirror(reflecting: value)
        guard mirror.displayStyle != .class else { return [] }
        return mirror.children.flatMap { values(type, in: $0.value) }
    }

    private func withLibrary(_ body: (LibraryModel) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryModel(rootURL: root, migrateLegacy: false, modelFactory: { config in
            XCTFail("First-run presentation must not create a VM control model")
            return ControlModel(config: config, startsAutomatically: false)
        })
        try body(library)
        XCTAssertTrue(library.vms.isEmpty)
        XCTAssertTrue(library.cachedControlModels.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }
}
