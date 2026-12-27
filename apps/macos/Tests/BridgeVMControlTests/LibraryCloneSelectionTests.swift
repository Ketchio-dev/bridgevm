import XCTest
@testable import BridgeVMControl

@MainActor
final class LibraryCloneSelectionTests: XCTestCase {
    func testCancelDuplicateKeepsTheReservationUntilCleanupAndDoesNotCancelANewCopy() async throws {
        let f = try fixture()
        defer { f.clean() }
        f.library.selectedID = f.selected.slug
        f.admitClone(operation: publishCopy)
        let job = try XCTUnwrap(f.library.cloneJobs[f.selected.slug])
        f.library.quitAfterVMPreparation = .init(confirmed: true) { XCTFail("Quit after a canceled copy") }
        f.library.cancelDuplicate(job, of: f.selected.slug)
        XCTAssertEqual(f.library.fileOperationTitle(for: f.selected.slug), "Canceling duplicate…")
        XCTAssertTrue(f.library.vmPreparationInProgress)
        try await f.finishClone()
        XCTAssertFalse(f.library.vmPreparationInProgress)
        XCTAssertNil(f.library.quitAfterVMPreparation)
        XCTAssertNil(f.library.cloneError)
        XCTAssertEqual(f.library.selectedID, f.selected.slug)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.assets.root.appendingPathComponent("copy").path))
        f.admitClone(operation: publishCopy)
        f.library.cancelDuplicate(job, of: f.selected.slug)
        try await f.finishClone()
        try assertCompleted(f, publishesCopy: true)
    }

    func testQueuedDuplicateDoesNotCopyAnOldRegistration() async throws {
        let f = try fixture()
        defer { f.clean() }
        f.library.selectedID = f.selected.slug
        f.admitClone(operation: publishCopy)
        let data = f.disk.deletingLastPathComponent().appendingPathComponent("data-1.raw")
        try Data("already attached".utf8).write(to: data)
        var updated = f.selected
        updated.dataDisks = ["data-1.raw"]
        f.assets.save(updated)
        try await f.finishClone()
        XCTAssertTrue(f.library.cloneError?.contains("Refresh Library") == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.assets.root.appendingPathComponent("copy").path))
        XCTAssertEqual(f.library.selectedID, updated.slug)
        XCTAssertEqual(f.library.latestConfiguration(for: updated), updated)
        XCTAssertEqual(try Data(contentsOf: data), Data("already attached".utf8))
    }

    func testSuccessfulCloneKeepsAnotherVMSelectedDuringAcceptedWork() async throws {
        let f = try fixture()
        defer { f.clean() }
        f.library.selectedID = f.selected.slug
        f.admitClone(operation: publishCopy)
        // This is the same selection binding written by the enabled sidebar.
        f.library.selectedID = f.generic.slug
        let selectedModel = try XCTUnwrap(f.library.selectedModel)
        XCTAssertTrue(selectedModel === f.model)
        try await f.finishClone()
        XCTAssertEqual(f.library.selectedID, f.generic.slug)
        XCTAssertTrue(f.library.selectedModel === selectedModel)
        try assertCompleted(f, publishesCopy: true)
    }

    func testSuccessfulCloneKeepsNewImportSelectionDuringAcceptedWork() async throws {
        let f = try fixture()
        defer { f.clean() }
        f.library.selectedID = f.selected.slug
        f.admitClone(operation: publishCopy)
        f.library.selectedID = LibraryModel.firstRunImportSelectionID
        try await f.finishClone()
        XCTAssertEqual(f.library.selectedID, LibraryModel.firstRunImportSelectionID)
        XCTAssertNil(f.library.selectedModel)
        try assertCompleted(f, publishesCopy: true)
    }

    func testSuccessfulCloneStillSelectsCopyWithoutNewNavigation() async throws {
        let f = try fixture()
        defer { f.clean() }
        f.library.selectedID = f.selected.slug
        f.admitClone(operation: publishCopy)
        try await f.finishClone()
        XCTAssertEqual(f.library.selectedID, "copy")
        XCTAssertEqual(f.library.selectedModel?.config.slug, "copy")
        try assertCompleted(f, publishesCopy: true)
    }

    func testFailedCloneKeepsNewSelectionAndReportsFailure() async throws {
        let f = try fixture()
        defer { f.clean() }
        f.library.selectedID = f.selected.slug
        f.admitClone { _, _, _ in nil }
        f.library.selectedID = f.generic.slug
        try await f.finishClone()
        XCTAssertEqual(f.library.selectedID, f.generic.slug)
        XCTAssertTrue(f.library.selectedModel === f.model)
        try assertCompleted(f, publishesCopy: false)
    }

    /// A duplicate of a large disk takes minutes; the row said "Stopped" all along.
    func testTheRowSaysDuplicatingWhileTheCopyIsMade() async throws {
        let f = try fixture()
        defer { f.clean() }
        f.admitClone(operation: publishCopy)
        let row = LibraryWorkspaceRow(library: f.library, config: f.selected,
                                      model: f.library.model(for: f.selected), selected: true)
        XCTAssertEqual(row.status.text, "Duplicating…")
        try await f.finishClone()
        XCTAssertNotEqual(row.status.text, "Duplicating…")
    }

    private func fixture() throws -> ReservedCloneGenericFixture {
        try ReservedCloneGenericFixture(kind: "fast-vz", shared: false)
    }

    private var publishCopy: LibraryCloneOperation {
        { name, source, root in
            // Publish only a tiny invented registration; never copy media or touch keys.
            var result = source
            result.id = "copy"; result.name = name; result.displayName = name
            result.bundlePath = root.appendingPathComponent("copy/bundle").path
            result.diskPath = nil
            try? FileManager.default.createDirectory(atPath: result.bundlePath, withIntermediateDirectories: true)
            return VMLibrary.createOutcome(result, rootURL: root).isCommitted ? result : nil
        }
    }

    private func assertCompleted(_ f: ReservedCloneGenericFixture, publishesCopy: Bool) throws {
        XCTAssertTrue(f.library.cloningSlugs.isEmpty)
        XCTAssertEqual(f.library.cloneError == nil, publishesCopy)
        if !publishesCopy {
            XCTAssertFalse(f.library.cloneError?.contains("destination bundle") ?? true,
                           "the half-made copy is already gone, so the text does not point at it")
        }
        XCTAssertEqual(f.library.vms.contains { $0.slug == "copy" }, publishesCopy)
        XCTAssertEqual(VMLibrary.list(rootURL: f.assets.root).contains { $0.slug == "copy" }, publishesCopy)
        XCTAssertEqual(try Data(contentsOf: f.disk), f.original)
        for (url, bytes) in f.registrations { XCTAssertEqual(try Data(contentsOf: url), bytes) }
    }
}
