import Foundation
import XCTest
@testable import BridgeVMControl

final class VMRelocationJournalTests: XCTestCase {
    private final class Faults: FileManager {
        let registration: URL
        let partial: Bool
        var refuseFirst = false
        var moves = 0
        init(registration: URL, partial: Bool) {
            self.registration = registration
            self.partial = partial
            super.init()
        }
        override func moveItem(at source: URL, to destination: URL) throws {
            moves += 1
            if refuseFirst && moves == 1 { throw CocoaError(.fileWriteNoPermission) }
            if partial && moves == 1 {
                try createDirectory(at: destination, withIntermediateDirectories: true)
                throw CocoaError(.fileWriteUnknown)
            }
            if moves == 2 {
                try setAttributes([.posixPermissions: 0o500], ofItemAtPath: registration.path)
            }
            try super.moveItem(at: source, to: destination)
        }
    }

    private func fixture() throws -> (root: URL, library: URL, config: VMConfig) {
        let fm = FileManager.default
        let root = LibraryDeletionTestDirectory.temporary.appendingPathComponent(UUID().uuidString)
        let library = root.appendingPathComponent("library")
        let source = root.appendingPathComponent("source/bundle.vmbridge")
        let config = VMConfig(id: "journal-fixture", name: "Journal Fixture",
            displayName: "Journal Fixture", backendKind: "hvf-engine",
            bundlePath: source.path, runnerPath: "", launchSpecPath: "",
            handoffPath: "", sshKeyPath: "", sshUser: "", leasesPath: "",
            guestName: "Windows", displayWidth: 800, displayHeight: 600)
        addTeardownBlock {
            try? fm.setAttributes([.posixPermissions: 0o700],
                ofItemAtPath: library.appendingPathComponent(config.slug).path)
            try? fm.removeItem(at: root)
        }
        try fm.createDirectory(at: source.appendingPathComponent("metadata/vtpm"),
                               withIntermediateDirectories: true)
        try Data("force-receipt-failure".utf8).write(to: source.appendingPathComponent("metadata/vtpm-lifecycle"))
        try Data("retained-media".utf8).write(to: source.appendingPathComponent("disk.raw"))
        XCTAssertTrue(VMLibrary.save(config, rootURL: library))
        return (root, library, config)
    }

    func testPendingRecordExcludesRegisteredVMAndCannotBeOverwritten() throws {
        let f = try fixture()
        XCTAssertEqual(VMLibrary.list(rootURL: f.library).count, 1)
        var moved = f.config
        moved.bundlePath = f.root.appendingPathComponent("target/bundle.vmbridge").path
        let pending = try VMRelocationJournal.begin(original: f.config, moved: moved, rootURL: f.library)
        let before = try Data(contentsOf: pending)
        XCTAssertThrowsError(try VMRelocationJournal.begin(original: f.config, moved: moved, rootURL: f.library))
        XCTAssertEqual(try Data(contentsOf: pending), before)
        XCTAssertTrue(VMLibrary.list(rootURL: f.library).isEmpty)
        XCTAssertFalse(VMLibrary.scan(rootURL: f.library).issues.isEmpty)
        // An import that finishes during a move reads the library again: the moving VM stays in it.
        let during = VMLibrary.scan(rootURL: f.library, moving: [f.config.slug])
        XCTAssertEqual(during.configs.map(\.slug), [f.config.slug])
        XCTAssertTrue(during.issues.isEmpty)
        try Data("incomplete-record".utf8).write(to: pending)
        XCTAssertTrue(VMLibrary.list(rootURL: f.library).isEmpty)
    }

    func testFailedRecoverySaveRetainsRecordAndExcludesStaleRegistration() throws {
        let f = try fixture()
        let registration = f.library.appendingPathComponent(f.config.slug)
        let faults = Faults(registration: registration, partial: false)
        let target = f.root.appendingPathComponent("target")
        XCTAssertNil(VMLibrary.moveWindowsHVFBundle(f.config, to: target,
                                                   rootURL: f.library, fileManager: faults))
        XCTAssertEqual(faults.moves, 2)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: registration.path)
        let stored = try JSONDecoder().decode(VMConfig.self,
            from: Data(contentsOf: registration.appendingPathComponent("vm.json")))
        XCTAssertEqual(stored.bundlePath, target.appendingPathComponent("bundle.vmbridge").path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stored.bundlePath))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: f.config.bundlePath).appendingPathComponent("disk.raw")),
                       Data("retained-media".utf8))
        XCTAssertTrue(VMRelocationJournal.isPending(f.config, rootURL: f.library))
        XCTAssertTrue(VMLibrary.list(rootURL: f.library).isEmpty)
        XCTAssertFalse(VMLibrary.scan(rootURL: f.library).issues.isEmpty)
    }

    /// A destination BridgeVM cannot write to: nothing moves, and the VM stays in the library as it was.
    /// The unfinished-move record used to stay and hide it, with no way back in the app.
    func testAMoveThatMovesNothingLeavesTheVMInTheLibrary() throws {
        let f = try fixture()
        let faults = Faults(registration: f.library.appendingPathComponent(f.config.slug), partial: false)
        faults.refuseFirst = true
        let target = f.root.appendingPathComponent("target")
        XCTAssertNil(VMLibrary.moveWindowsHVFBundle(f.config, to: target,
                                                   rootURL: f.library, fileManager: faults))
        XCTAssertEqual(faults.moves, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.config.bundlePath))
        XCTAssertFalse(VMRelocationJournal.isPending(f.config, rootURL: f.library))
        XCTAssertEqual(VMLibrary.list(rootURL: f.library).map(\.slug), [f.config.slug])
    }

    /// Another VM wins the destination while the first VM is syncing its staged copy.
    private final class PublishWinner: FileManager {
        let winner: URL
        let destination: URL
        init(winner: URL, destination: URL) {
            self.winner = winner
            self.destination = destination
        }
        override func subpathsOfDirectory(atPath path: String) throws -> [String] {
            let paths = try super.subpathsOfDirectory(atPath: path)
            try super.moveItem(at: winner, to: destination)
            return paths
        }
    }

    func testAnotherMoveWinsTheSameDestinationDuringCopy() throws {
        let f = try fixture()
        let base = ProcessInfo.processInfo.environment["BRIDGEVM_TEST_SECOND_VOLUME"].map { URL(fileURLWithPath: $0) } ?? f.root
        let parent = base.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: parent) }
        let destination = parent.appendingPathComponent("bundle.vmbridge")
        let winner = f.root.appendingPathComponent("winner")
        let fm = PublishWinner(winner: winner, destination: destination)
        try fm.createDirectory(at: winner, withIntermediateDirectories: false)
        try Data([42]).write(to: winner.appendingPathComponent("disk.raw"))
        XCTAssertNil(VMLibrary.moveWindowsHVFBundle(f.config, to: parent, rootURL: f.library,
                                                     fileManager: fm, acrossVolumes: true))
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("disk.raw")), Data([42]))
        let source = URL(fileURLWithPath: f.config.bundlePath)
        XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("disk.raw")), Data("retained-media".utf8))
        XCTAssertEqual(VMLibrary.list(rootURL: f.library).map(\.bundlePath), [source.path])
        try fm.removeItem(at: destination)
        try fm.createDirectory(at: winner, withIntermediateDirectories: false)
        XCTAssertNil(VMLibrary.moveWindowsHVFBundle(f.config, to: parent, rootURL: f.library,
                                                     fileManager: fm, acrossVolumes: true))
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: destination.path).isEmpty)
        XCTAssertEqual(VMLibrary.list(rootURL: f.library).map(\.bundlePath), [source.path])
    }

    func testOrdinaryMoveToExternalDrive() throws {
        let f = try fixture()
        let fm = FileManager.default
        let base = ProcessInfo.processInfo.environment["BRIDGEVM_TEST_SECOND_VOLUME"].map { URL(fileURLWithPath: $0) } ?? f.root
        let parent = base.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: parent) }
        let source = URL(fileURLWithPath: f.config.bundlePath)
        try fm.removeItem(at: source.appendingPathComponent("metadata/vtpm-lifecycle"))
        let moved = try XCTUnwrap(VMLibrary.moveWindowsHVFBundle(f.config, to: parent, rootURL: f.library))
        XCTAssertEqual(VMLibrary.list(rootURL: f.library).map(\.bundlePath), [moved.bundlePath])
        XCTAssertFalse(fm.fileExists(atPath: source.path))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: moved.bundlePath).appendingPathComponent("disk.raw")),
                       Data("retained-media".utf8))
        let home = f.library.appendingPathComponent(f.config.slug)
        let returned = try XCTUnwrap(VMLibrary.moveWindowsHVFBundle(moved, to: home, rootURL: f.library))
        XCTAssertEqual(returned.bundlePath, home.appendingPathComponent("bundle.vmbridge").path)
    }

    private final class LostAfterPublication: FileManager {
        let destination: URL
        init(destination: URL) { self.destination = destination }
        override func removeItem(at url: URL) throws {
            if url.lastPathComponent == ".relocation-pending.json" { return try super.removeItem(at: url) }
            try super.moveItem(at: destination, to: destination.appendingPathExtension("offline"))
            throw CocoaError(.fileWriteFileExists)
        }
    }

    func testLostDestinationAfterPublicationKeepsTheMoveBlocked() throws {
        let f = try fixture()
        let parent = f.root.appendingPathComponent("drive")
        let fm = LostAfterPublication(destination: parent.appendingPathComponent("bundle.vmbridge"))
        XCTAssertNil(VMLibrary.moveWindowsHVFBundle(f.config, to: parent, rootURL: f.library,
                                                     fileManager: fm, acrossVolumes: true))
        XCTAssertTrue(fm.fileExists(atPath: fm.destination.appendingPathExtension("offline").path))
        XCTAssertTrue(VMRelocationJournal.isPending(f.config, rootURL: f.library))
        XCTAssertTrue(VMLibrary.list(rootURL: f.library).isEmpty)
    }

    func testInitialPartialMoveRetainsBothLocationsAndBlocksEntry() throws {
        let f = try fixture()
        let faults = Faults(registration: f.library.appendingPathComponent(f.config.slug), partial: true)
        let target = f.root.appendingPathComponent("target")
        XCTAssertNil(VMLibrary.moveWindowsHVFBundle(f.config, to: target,
                                                   rootURL: f.library, fileManager: faults))
        XCTAssertEqual(faults.moves, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.config.bundlePath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.appendingPathComponent("bundle.vmbridge").path))
        XCTAssertTrue(VMRelocationJournal.isPending(f.config, rootURL: f.library))
        XCTAssertTrue(VMLibrary.list(rootURL: f.library).isEmpty)
    }

    /// The app died while it copied a VM to another drive: the VM was out of the library for good.
    func testAnInterruptedCopyLeavesTheVMInTheLibraryAtTheNextStart() throws {
        let f = try fixture()
        var moved = f.config
        moved.bundlePath = f.root.appendingPathComponent("drive/bundle.vmbridge").path
        let id = UUID()
        let copy = VMRelocationJournal.unfinishedCopy(of: moved.bundlePath, id: id)
        _ = try VMRelocationJournal.begin(original: f.config, moved: moved, rootURL: f.library, copyID: id)
        // The drive is not attached: the original may be half removed, so nothing is assumed.
        XCTAssertTrue(LibraryInitialScan.perform(rootURL: f.library, migrateLegacy: false).configs.isEmpty)
        try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        XCTAssertTrue(VMLibrary.cloneOrCopyFile(from: f.config.bundlePath, to: copy.path, clone: false))
        let fd = try XCTUnwrap(VMRelocationJournal.lock(f.config, rootURL: f.library))
        XCTAssertTrue(LibraryInitialScan.perform(rootURL: f.library, migrateLegacy: false).configs.isEmpty)
        close(fd)
        let scan = LibraryInitialScan.perform(rootURL: f.library, migrateLegacy: false)
        XCTAssertEqual(scan.configs.map(\.bundlePath), [f.config.bundlePath])
        XCTAssertEqual(scan.issues.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
        XCTAssertTrue(LibraryInitialScan.perform(rootURL: f.library, migrateLegacy: false).issues.isEmpty)
    }

    func testRelaunchAfterFinalRenameDoesNotChooseOrRemoveEitherFolder() throws {
        let f = try fixture()
        let fm = FileManager.default
        var moved = f.config
        let destination = f.root.appendingPathComponent("drive/bundle.vmbridge")
        moved.bundlePath = destination.path
        let pending = try VMRelocationJournal.begin(original: f.config, moved: moved, rootURL: f.library)
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = URL(fileURLWithPath: f.config.bundlePath)
        try fm.moveItem(at: original, to: destination)
        XCTAssertTrue(LibraryInitialScan.perform(rootURL: f.library, migrateLegacy: false).configs.isEmpty)
        try fm.createDirectory(at: original, withIntermediateDirectories: true)
        let scan = LibraryInitialScan.perform(rootURL: f.library, migrateLegacy: false)
        XCTAssertTrue(scan.configs.isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: original.path))
        XCTAssertTrue(fm.fileExists(atPath: pending.path))
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("disk.raw")), Data("retained-media".utf8))
    }

    func testStartupNeverDiscardsAChangedRegistrationOrItsFiles() throws {
        let f = try fixture()
        var moved = f.config
        moved.bundlePath = f.root.appendingPathComponent("drive/bundle.vmbridge").path
        let id = UUID()
        let copy = VMRelocationJournal.unfinishedCopy(of: moved.bundlePath, id: id)
        _ = try VMRelocationJournal.begin(original: f.config, moved: moved, rootURL: f.library, copyID: id)
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        let source = URL(fileURLWithPath: f.config.bundlePath)
        let saved = f.root.appendingPathComponent("saved")
        try FileManager.default.moveItem(at: source, to: saved)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        XCTAssertTrue(LibraryInitialScan.perform(rootURL: f.library, migrateLegacy: false).configs.isEmpty)
        try FileManager.default.removeItem(at: source)
        try FileManager.default.moveItem(at: saved, to: source)
        var changed = f.config
        changed.bundlePath = copy.path
        XCTAssertTrue(VMLibrary.save(changed, rootURL: f.library))
        let scan = LibraryInitialScan.perform(rootURL: f.library, migrateLegacy: false)
        XCTAssertTrue(scan.configs.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
        XCTAssertTrue(VMRelocationJournal.isPending(f.config, rootURL: f.library))
    }

    @MainActor
    func testRefreshAfterReconnectingAnInterruptedMove() throws {
        let f = try fixture()
        var moved = f.config
        moved.bundlePath = f.root.appendingPathComponent("drive/bundle.vmbridge").path
        let id = UUID()
        let copy = VMRelocationJournal.unfinishedCopy(of: moved.bundlePath, id: id)
        _ = try VMRelocationJournal.begin(original: f.config, moved: moved, rootURL: f.library, copyID: id)
        let model = LibraryModel(rootURL: f.library, migrateLegacy: false, startsModelsAutomatically: false)
        XCTAssertTrue(model.vms.isEmpty)
        let pending = try XCTUnwrap(model.libraryIssues.first)
        XCTAssertTrue(pending.message.contains("Refresh Library"))
        XCTAssertEqual(pending.revealURL, pending.entry)
        XCTAssertEqual(pending.entry.lastPathComponent, f.config.slug)
        XCTAssertEqual(pending.displayPath, pending.path)
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        let unrelated = copy.appendingPathComponent("keep")
        try Data([42]).write(to: unrelated)
        model.reload()
        let recovered = try XCTUnwrap(model.libraryIssues.first)
        XCTAssertEqual(recovered.id, pending.id)
        XCTAssertEqual(recovered.entry, pending.entry)
        XCTAssertTrue(recovered.message.contains(copy.path))
        XCTAssertEqual(recovered.revealURL.path, copy.path)
        XCTAssertEqual(recovered.displayPath, copy.path)
        XCTAssertEqual(model.vms.map(\.bundlePath), [f.config.bundlePath])
        model.reload()
        XCTAssertTrue(model.libraryIssues.isEmpty)
        XCTAssertEqual(model.vms.map(\.slug), [f.config.slug])
        XCTAssertEqual(try Data(contentsOf: unrelated), Data([42]))
        let original = URL(fileURLWithPath: f.config.bundlePath)
        XCTAssertEqual(try Data(contentsOf: original.appendingPathComponent("disk.raw")), Data("retained-media".utf8))
    }

    /// Every bundle is named bundle.vmbridge, so a second VM moved into the same folder, or a VM moved to
    /// the folder it is in, is refused up front with its own sentence, not "could not confirm the move".
    func testAFolderThatAlreadyHoldsABundleIsNamed() throws {
        let f = try fixture()
        let source = URL(fileURLWithPath: f.config.bundlePath)
        XCTAssertEqual(LibraryModel.moveDestinationRefusal(f.config, to: source.deletingLastPathComponent()),
                       "This VM is already in that folder. Choose another one.")
        let occupied = f.root.appendingPathComponent("VMs")
        XCTAssertNil(LibraryModel.moveDestinationRefusal(f.config, to: occupied))
        let leftover = occupied.appendingPathComponent("bundle.vmbridge.unfinished")
        try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: true)
        XCTAssertEqual(LibraryModel.moveDestinationRefusal(f.config, to: occupied),
                       "“VMs” contains an unfinished copy. Keep it and choose another folder.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: leftover.path))
        try FileManager.default.createDirectory(at: occupied.appendingPathComponent("bundle.vmbridge"),
                                                withIntermediateDirectories: true)
        XCTAssertEqual(LibraryModel.moveDestinationRefusal(f.config, to: occupied),
                       "“VMs” already holds another VM. Choose another folder, or make a new folder for this VM.")
    }
}
