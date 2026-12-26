import SwiftUI
import XCTest
@testable import BridgeVMControl

@MainActor
final class CreateVMPrerequisitePresentationTests: XCTestCase {
    func testDefaultMemoryIsAnAvailableChoiceOnEightGiBAndLargerMacs() {
        for (hostGiB, expectedMiB) in [(8, 4096), (16, 6144)] {
            let memory = CreateVMMemoryOptions(hostBytes: UInt64(hostGiB) << 30)
            XCTAssertEqual(memory.recommendedMiB, expectedMiB)
            XCTAssertTrue(memory.choicesMiB.contains(memory.recommendedMiB))
        }
    }

    func testWindowsDoesNotInheritALinuxOnlyDiskSize() {
        var draft = NewVMDraft()
        draft.kind = .linux
        draft.diskGiB = 16
        draft.kind = .installWindows
        XCTAssertEqual(draft.diskGiB, 64)
        draft.kind = .linux
        draft.diskGiB = 128
        draft.kind = .installWindows
        XCTAssertEqual(draft.diskGiB, 128)
    }

    func testSwitchingGuestKeepsEachDiskWithItsOwnSettings() {
        var draft = NewVMDraft(kind: .importDisk, windowsDisk: "Windows.raw", varsPath: "Windows.fd")
        draft.kind = .linux
        XCTAssertFalse(draft.ready)
        draft.diskPath = "Fedora.raw"
        XCTAssertEqual(draft.importInputs?.varsPath, "")
        draft.linuxVarsPath = "Fedora.fd"
        draft.kind = .importDisk
        XCTAssertEqual(draft.importInputs?.diskPath, "Windows.raw")
        XCTAssertEqual(draft.importInputs?.varsPath, "Windows.fd")
        draft.kind = .linux
        XCTAssertEqual(draft.importInputs?.diskPath, "Fedora.raw")
        draft.diskPath = "Fedora.raw"
        XCTAssertEqual(draft.importInputs?.varsPath, "Fedora.fd", "retry the same disk")
        draft.diskPath = "Ubuntu.raw"
        XCTAssertEqual(draft.importInputs?.varsPath, "")
    }

    func testEveryChoiceStartsWithoutCreationWarning() throws {
        try withLibrary { library in
            for (kind, hint): (NewVMDraft.Kind, String) in [
                (.importDisk, "Choose the Windows disk to continue."),
                (.linux, "Choose a Linux installer ISO or disk to continue."),
                (.installWindows, "Choose a Windows 11 Arm ISO to continue."),
            ] {
                let sheet = self.sheet(library, NewVMDraft(kind: kind))
                let footer = try footer(of: sheet)
                XCTAssertFalse(footer.canCreate)
                XCTAssertEqual(footer.hint, hint, "a greyed-out Create says what it needs")
                XCTAssertEqual(footer.error, "")
                XCTAssertEqual(footer.failureCode, "")
            }
        }
    }

    /// The sheet asked for a Windows 11 Arm ISO and never said where to get one.
    func testInstallFieldsLinkToMicrosoftsWindowsISODownload() throws {
        try withLibrary { library in
            let sheet = self.sheet(library, NewVMDraft())
            let fields = try XCTUnwrap(values(CreateWindowsInstallFields.self, in: sheet.body).first)
            XCTAssertTrue(links(in: fields).contains(
                URL(string: "https://www.microsoft.com/en-us/software-download/windows11arm64")!))
        }
    }

    // Reflect through View: spelling out the concrete body in the optimized test bundle
    // links against unavailable SwiftUI task and tag type descriptors on Xcode 27.
    private func links(in view: some View) -> [URL] {
        values(URL.self, in: view.body)
    }

    func testReadyMediaUsesAnEditableWindowsNameAndRequiresAReplacementWhenCleared() throws {
        try withLibrary { library in
            let half = try footer(of: sheet(library, NewVMDraft(isoPath: "Windows.iso", driverFolder: "drivers")))
            XCTAssertEqual(half.hint, "Choose the SHA-256 manifest to continue.")
            var draft = NewVMDraft(isoPath: "Windows.iso")
            XCTAssertFalse(draft.ready, "wait for the edition list")
            draft.iso = .init()
            let install = sheet(library, draft)
            XCTAssertEqual(install.draft.name, "Windows 11")
            XCTAssertTrue(install.canCreate)
            let cleared = try footer(of: sheet(library, NewVMDraft(enteredName: "", isoPath: "Windows.iso")))
            XCTAssertEqual(cleared.hint, "Enter a name to create this VM.")
            XCTAssertFalse(cleared.canCreate)

            let disk = try footer(of: sheet(library, NewVMDraft(kind: .importDisk, enteredName: "  ", windowsDisk: "Windows.raw")))
            XCTAssertEqual(disk.hint, "Enter a name to create this VM.")
            XCTAssertFalse(disk.canCreate)
            let named = try footer(of: sheet(library, NewVMDraft(kind: .importDisk, enteredName: "연구실 Windows 東京", windowsDisk: "Windows.raw")))
            XCTAssertNil(named.hint)
            XCTAssertTrue(named.canCreate)
        }
    }

    func testExistingCreationErrorRemainsVisibleBeforePrerequisiteGuidance() throws {
        try withLibrary { library in
            let sheet = CreateVMSheet(library: library, draft: .constant(NewVMDraft()),
                error: "Owned publication refusal", creationFailureCode: "vm-publication-unconfirmed")
            let footer = try footer(of: sheet)
            XCTAssertEqual(footer.error, "Owned publication refusal")
            XCTAssertEqual(footer.failureCode, "vm-publication-unconfirmed")
            XCTAssertEqual(CreateVMCreationFooter.errorIdentifier(footer.failureCode),
                           "bridgevm.create.error.vm-publication-unconfirmed")
            XCTAssertEqual(CreateVMCreationFooter.errorIdentifier(""), "bridgevm.create.error")
        }
    }

    func testWorkingAndPublishedRecoveryDoNotShowPrerequisiteGuidance() throws {
        try withLibrary { library in
            library.preparingNewVM = true
            let working = try footer(of: sheet(library, NewVMDraft()))
            library.preparingNewVM = false
            XCTAssertFalse(working.canCreate)
            XCTAssertEqual(working.error, "")
            var recovery = CreateVMCreationState()
            _ = recovery.complete(.publishedButUnsynced(config, "Owned warning")) { _ in false }
            let footer = try footer(of: CreateVMSheet(library: library, draft: .constant(NewVMDraft()), creationState: recovery))
            XCTAssertTrue(footer.recoveryAvailable)
            XCTAssertEqual(footer.error, "")
            XCTAssertEqual(footer.failureCode, "")
        }
    }

    private var config: VMConfig {
        VMConfig(id: "owned", name: "Owned", displayName: "Owned", backendKind: "hvf-engine",
            bootMode: "direct-kernel", bundlePath: "/owned/bundle", runnerPath: "", launchSpecPath: "",
            handoffPath: "", sshKeyPath: "", sshUser: "", leasesPath: "", guestName: "owned",
            displayWidth: 1280, displayHeight: 800)
    }

    private func sheet(_ library: LibraryModel, _ draft: NewVMDraft) -> CreateVMSheet {
        CreateVMSheet(library: library, draft: .constant(draft))
    }

    private func footer(of sheet: CreateVMSheet) throws -> CreateVMCreationFooter {
        try XCTUnwrap(values(CreateVMCreationFooter.self, in: sheet.body).first)
    }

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
        let library = LibraryModel(rootURL: root, migrateLegacy: false, startsModelsAutomatically: false)
        try body(library)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }
}
