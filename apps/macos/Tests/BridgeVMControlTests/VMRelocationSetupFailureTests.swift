import Foundation
import XCTest
@testable import BridgeVMControl

final class VMRelocationSetupFailureTests: XCTestCase {
    private final class Refusal: FileManager {
        var moves = 0
        override func createDirectory(at url: URL, withIntermediateDirectories createIntermediates: Bool,
                                      attributes: [FileAttributeKey: Any]? = nil) throws {
            throw CocoaError(.fileWriteNoPermission)
        }
        override func moveItem(at source: URL, to destination: URL) throws {
            moves += 1
            throw CocoaError(.fileWriteUnknown)
        }
    }

    func testParentCreationFailureDoesNotBlockUnmovedVM() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? fm.removeItem(at: root) }
        let library = root.appendingPathComponent("library")
        let source = root.appendingPathComponent("source/bundle.vmbridge")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        let config = VMConfig(id: "setup-fixture", name: "Setup Fixture",
            displayName: "Setup Fixture", backendKind: "hvf-engine",
            bundlePath: source.path, runnerPath: "", launchSpecPath: "",
            handoffPath: "", sshKeyPath: "", sshUser: "", leasesPath: "",
            guestName: "Windows", displayWidth: 800, displayHeight: 600)
        XCTAssertTrue(VMLibrary.save(config, rootURL: library))
        let faults = Refusal()
        let parent = root.appendingPathComponent("destination")
        XCTAssertNil(VMLibrary.moveWindowsHVFBundle(config, to: parent,
                                                   rootURL: library, fileManager: faults))
        XCTAssertEqual(faults.moves, 0)
        XCTAssertFalse(VMRelocationJournal.isPending(config, rootURL: library))
        XCTAssertEqual(VMLibrary.list(rootURL: library).first?.bundlePath, source.path)
        XCTAssertTrue(fm.fileExists(atPath: source.path))
        XCTAssertFalse(fm.fileExists(atPath: parent.path))
    }

    /// The drive that holds the VM drops out while its files are copied to another drive: the copy fails and
    /// its partial copy is removed, so nothing is at the destination and the original can't be seen. The
    /// record of an unfinished move stayed and hid the VM for good, also once the drive was back with its
    /// files untouched. With nothing at the destination the VM stays where vm.json says.
    private final class SourceDriveDrops: FileManager {
        let unplugged: URL
        init(unplugged: URL) { self.unplugged = unplugged; super.init() }
        override func moveItem(at source: URL, to destination: URL) throws {
            try super.moveItem(at: source, to: unplugged)
            throw CocoaError(.fileReadNoSuchFile)
        }
    }

    func testTheVMComesBackWhenTheDriveThatDroppedDuringAMoveIsReconnected() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? fm.removeItem(at: root) }
        let library = root.appendingPathComponent("library")
        let source = root.appendingPathComponent("external/bundle.vmbridge")
        try fm.createDirectory(at: source.appendingPathComponent("disks"), withIntermediateDirectories: true)
        try Data("untouched".utf8).write(to: source.appendingPathComponent("disks/hvf-target.raw"))
        let config = VMConfig(id: "drive-drop", name: "Drive Drop",
            displayName: "Drive Drop", backendKind: "hvf-engine",
            bundlePath: source.path, runnerPath: "", launchSpecPath: "",
            handoffPath: "", sshKeyPath: "", sshUser: "", leasesPath: "",
            guestName: "Windows", displayWidth: 800, displayHeight: 600)
        XCTAssertTrue(VMLibrary.save(config, rootURL: library))
        let parent = root.appendingPathComponent("internal")
        let unplugged = root.appendingPathComponent("unplugged")

        XCTAssertNil(VMLibrary.moveWindowsHVFBundle(config, to: parent, rootURL: library,
                                                   fileManager: SourceDriveDrops(unplugged: unplugged)))
        XCTAssertFalse(fm.fileExists(atPath: parent.appendingPathComponent("bundle.vmbridge").path))
        XCTAssertFalse(fm.fileExists(atPath: source.path))

        try fm.moveItem(at: unplugged, to: source) // the drive is back, its files as they were
        XCTAssertFalse(VMRelocationJournal.isPending(config, rootURL: library))
        XCTAssertEqual(VMLibrary.list(rootURL: library).map(\.bundlePath), [source.path])
        XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("disks/hvf-target.raw")), Data("untouched".utf8))
    }
}
