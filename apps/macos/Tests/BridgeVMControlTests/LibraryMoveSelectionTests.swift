import XCTest
@testable import BridgeVMControl

@MainActor
final class LibraryMoveSelectionTests: XCTestCase {
    func testSuccessfulMovePreservesAnotherVMSelectedAfterAdmission() async throws {
        let f = try LibraryMoveSelectionFixture()
        try f.admit()
        // The active LibraryWorkspaceList row writes the same selectedID property.
        f.library.selectedID = f.other.slug
        XCTAssertTrue(f.library.selectedModel === f.otherModel)
        try await f.finish()
        try f.assertMoved()
        XCTAssertEqual(f.library.selectedID, f.other.slug)
        XCTAssertTrue(f.library.selectedModel === f.otherModel)
    }

    func testSuccessfulMovePreservesNewImportSelectedAfterAdmission() async throws {
        let f = try LibraryMoveSelectionFixture()
        try f.admit()
        f.library.selectedID = LibraryModel.firstRunImportSelectionID
        try await f.finish()
        try f.assertMoved()
        XCTAssertEqual(f.library.selectedID, LibraryModel.firstRunImportSelectionID)
        XCTAssertNil(f.library.selectedModel)
    }

    func testSuccessfulMoveRetainsSourceSelectionWithoutNewNavigation() async throws {
        let f = try LibraryMoveSelectionFixture()
        try f.admit()
        try await f.finish()
        try f.assertMoved()
        XCTAssertEqual(f.library.selectedID, f.source.slug)
        XCTAssertEqual(f.library.selectedModel?.config.bundlePath, f.assets.destination.path)
    }

    func testAnUnwritableDestinationExplainsWhereToRetry() async throws {
        let f = try LibraryMoveSelectionFixture()
        let parent = f.assets.destinationParent
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: parent.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path) }
        try XCTSkipIf(FileManager.default.isWritableFile(atPath: parent.path), "fixture needs an unwritable folder")
        try f.admit()
        try await f.finish()
        try f.assets.assertReadable(f.source)
        XCTAssertFalse(VMRelocationJournal.isPending(f.source, rootURL: f.assets.libraryRoot))
        XCTAssertTrue(f.library.vms.contains(f.source))
        let message = try XCTUnwrap(f.library.moveError)
        XCTAssertTrue(message.contains("still in its original folder"), message)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
        f.library.moveError = nil
        try f.admit()
        try await f.finish()
        try f.assertMoved()
    }

    /// An occupied folder is refused before anything is scheduled or moved.
    func testOccupiedDestinationIsRefusedUpFrontAndKeepsSelectionAndBothLocations() throws {
        let f = try LibraryMoveSelectionFixture()
        let sentinel = try f.occupyDestination()
        f.library.selectedID = f.other.slug
        f.library.moveWindowsHVFBundle(f.source, to: f.assets.destinationParent)
        XCTAssertEqual(f.scheduledJobs, 0, "nothing is scheduled")
        XCTAssertTrue(f.library.movingSlugs.isEmpty)
        XCTAssertNotNil(f.library.moveError)
        XCTAssertEqual(f.library.selectedID, f.other.slug)
        XCTAssertTrue(f.library.selectedModel === f.otherModel)
        try f.assets.assertReadable(f.source)
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("owned occupied destination".utf8))
        XCTAssertFalse(VMRelocationJournal.isPending(f.source, rootURL: f.assets.libraryRoot))
    }
}
