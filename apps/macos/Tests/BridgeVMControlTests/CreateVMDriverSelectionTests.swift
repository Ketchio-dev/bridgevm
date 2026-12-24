import XCTest
@testable import BridgeVMControl

final class CreateVMDriverSelectionTests: XCTestCase {
    private let automatic = HvfWindowsDriverPayloadFetch.Prepared(payloadDirectory: "automatic", manifestPath: "automatic.tsv")
    private let failure = HvfWindowsDriverPayloadFetch.Failure(message: "Fixture download failed")

    func testManualChoiceWinsOverAnInFlightAutomaticResult() {
        var selection = CreateVMDriverSelection()
        selection.choosePayload("previous")
        selection.chooseManifest("previous.tsv")
        XCTAssertTrue(selection.beginFetch())
        XCTAssertFalse(selection.ready)
        selection.chooseManifest("manual.tsv")
        XCTAssertTrue(selection.ready)
        XCTAssertFalse(selection.beginFetch(), "The previous worker still owns the cache operation")
        selection.finishFetch(.success(automatic))
        XCTAssertEqual(selection.payloadPath, "previous")
        XCTAssertEqual(selection.manifestPath, "manual.tsv")
        XCTAssertEqual(selection.status, .manual)
        XCTAssertFalse(selection.fetchInFlight)

        XCTAssertTrue(selection.beginFetch())
        selection.payload = "previous"
        XCTAssertEqual(selection.status, .preparing, "a field writing back its own text chose nothing")
        selection.payload = "other"
        selection.finishFetch(.failure(failure))
        XCTAssertEqual(selection.status, .manual)
        XCTAssertTrue(selection.ready)
    }

    @MainActor
    func testOnlyTheISOInstallWaitsForTheChosenAutomaticDrivers() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryModel(rootURL: root, migrateLegacy: false, startsModelsAutomatically: false)
        var selection = CreateVMDriverSelection()
        selection.choosePayload("previous")
        selection.chooseManifest("previous.tsv")
        XCTAssertTrue(selection.beginFetch())

        let install = CreateVMSheet(library: library, draft: .constant(
            NewVMDraft(name: "Fixture", isoPath: "fixture.iso", drivers: selection)))
        XCTAssertFalse(install.canCreate)
        install.create()
        XCTAssertFalse(library.preparingNewVM)
        let imported = CreateVMSheet(library: library, draft: .constant(
            NewVMDraft(kind: .importDisk, name: "Fixture", drivers: selection, diskPath: "fixture.raw")))
        XCTAssertTrue(imported.canCreate)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testAutomaticSuccessAndFailureReflectTheDisplayedPair() {
        var selection = CreateVMDriverSelection()
        XCTAssertTrue(selection.beginFetch())
        selection.finishFetch(.failure(failure))
        XCTAssertEqual(selection.status, .failed(failure.message))
        XCTAssertFalse(selection.ready)

        XCTAssertTrue(selection.beginFetch())
        selection.showDownload(40)
        selection.showDownload(30)
        XCTAssertEqual(selection.downloadPercent, 40, "A late progress update never moves it back")
        selection.finishFetch(.success(automatic))
        XCTAssertNil(selection.downloadPercent)
        XCTAssertEqual(selection.status, .prepared)
        XCTAssertEqual(selection.payloadPath, automatic.payloadDirectory)
        XCTAssertEqual(selection.manifestPath, automatic.manifestPath)
        XCTAssertTrue(selection.ready)

        XCTAssertTrue(selection.beginFetch())
        XCTAssertFalse(selection.ready)
        selection.finishFetch(.failure(failure))
        XCTAssertEqual(selection.status, .failed(failure.message))
        XCTAssertEqual(selection.payloadPath, automatic.payloadDirectory)
        XCTAssertEqual(selection.manifestPath, automatic.manifestPath)
        XCTAssertTrue(selection.ready)
    }

    /// The own-driver rows start collapsed; a failed download or a path the user chose opens them.
    func testOwnDriverRowsOpenAfterAFailedDownloadOrAChosenPath() {
        var selection = CreateVMDriverSelection()
        XCTAssertFalse(selection.showsOwnDrivers)
        XCTAssertTrue(selection.beginFetch())
        selection.finishFetch(.success(automatic))
        XCTAssertFalse(selection.showsOwnDrivers, "A successful download keeps them collapsed")
        XCTAssertTrue(selection.beginFetch())
        selection.finishFetch(.failure(failure))
        XCTAssertTrue(selection.showsOwnDrivers)

        var chosen = CreateVMDriverSelection()
        chosen.chooseManifest("manifest.tsv")
        XCTAssertTrue(chosen.showsOwnDrivers)
    }
}
