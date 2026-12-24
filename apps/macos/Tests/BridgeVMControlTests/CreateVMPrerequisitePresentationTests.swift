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

    /// With an ISO but no drivers, Create was greyed out and nothing said why.
    func testAnISOWithoutDriversSaysDriversAreNeeded() throws {
        try withLibrary { library in
            let footer = try footer(of: sheet(library, NewVMDraft(isoPath: "Windows.iso")))
            XCTAssertFalse(footer.canCreate)
            XCTAssertEqual(footer.hint, "Choose Download Drivers to continue.")
        }
    }

    func testManualDriverHintsFollowTheMissingFileInsteadOfSendingUsersBackToDownload() throws {
        try withLibrary { library in
            var drivers = CreateVMDriverSelection()
            @MainActor func currentFooter() throws -> CreateVMCreationFooter {
                try footer(of: sheet(library, NewVMDraft(isoPath: "Windows.iso", drivers: drivers)))
            }
            drivers.choosePayload("drivers")
            XCTAssertEqual(try currentFooter().hint, "Choose the SHA-256 manifest to continue.")
            XCTAssertTrue(drivers.beginFetch())
            XCTAssertNil(try currentFooter().hint, "Progress replaces the hint during a download")
            drivers.finishFetch(.failure(HvfWindowsDriverPayloadFetch.Failure(message: "Offline")))
            XCTAssertEqual(try currentFooter().hint, "Choose the SHA-256 manifest to continue.")
            drivers = CreateVMDriverSelection()
            drivers.chooseManifest("manifest.tsv")
            XCTAssertEqual(try currentFooter().hint, "Choose the driver folder to continue.")
            drivers.choosePayload("drivers")
            XCTAssertNil(try currentFooter().hint)
            XCTAssertTrue(try currentFooter().canCreate)
        }
    }

    /// The sheet asked for a Windows 11 Arm ISO and never said where to get one.
    func testInstallFieldsLinkToMicrosoftsWindowsISODownload() throws {
        try withLibrary { library in
            let sheet = self.sheet(library, NewVMDraft())
            let fields = try XCTUnwrap(values(CreateWindowsInstallFields.self, in: sheet.body).first)
            XCTAssertTrue(values(URL.self, in: fields.body).contains(
                URL(string: "https://www.microsoft.com/en-us/software-download/windows11arm64")!))
        }
    }

    func testReadyMediaUsesAnEditableWindowsNameAndRequiresAReplacementWhenCleared() throws {
        try withLibrary { library in
            var drivers = CreateVMDriverSelection()
            drivers.choosePayload("drivers")
            drivers.chooseManifest("manifest.tsv")
            let install = sheet(library, NewVMDraft(isoPath: "Windows.iso", drivers: drivers))
            XCTAssertEqual(install.draft.name, "Windows 11")
            XCTAssertTrue(install.canCreate)
            let cleared = try footer(of: sheet(library, NewVMDraft(name: "", isoPath: "Windows.iso", drivers: drivers)))
            XCTAssertEqual(cleared.hint, "Enter a name to create this VM.")
            XCTAssertFalse(cleared.canCreate)

            let disk = try footer(of: sheet(library, NewVMDraft(kind: .importDisk, name: "  ", diskPath: "Windows.raw")))
            XCTAssertEqual(disk.hint, "Enter a name to create this VM.")
            XCTAssertFalse(disk.canCreate)
            let named = try footer(of: sheet(library, NewVMDraft(kind: .importDisk, name: "연구실 Windows 東京", diskPath: "Windows.raw")))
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
