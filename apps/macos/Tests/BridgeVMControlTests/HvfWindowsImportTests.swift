import XCTest
@testable import BridgeVMControl

final class HvfWindowsImportTests: XCTestCase {
    func testRejectsWrongVarsSizeAndLeavesContainerDisksToTheConverter() throws {
        let temp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: temp) }
        let raw = temp.appendingPathComponent("installed.raw")
        let vars = temp.appendingPathComponent("vars.fd")
        try Data([1]).write(to: raw)
        try Data([2]).write(to: vars)
        XCTAssertTrue(VMLibrary.windowsHVFImportError(targetDiskPath: raw.path, varsPath: vars.path)?.contains("64 MiB") == true)

        let varsHandle = try FileHandle(forWritingTo: vars)
        try varsHandle.truncate(atOffset: VMLibrary.windowsHVFVarsBytes)
        try varsHandle.close()
        try Data([0x51, 0x46, 0x49, 0xfb, 0, 0, 0, 3]).write(to: raw)
        XCTAssertNil(VMLibrary.windowsHVFImportError(targetDiskPath: raw.path, varsPath: vars.path))
        try Data("vhdxfile".utf8).write(to: raw)
        XCTAssertNil(VMLibrary.windowsHVFImportError(targetDiskPath: raw.path, varsPath: vars.path))
    }

    func testRejectsSameResolvedFileForDiskAndVars() throws {
        let temp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: temp) }
        let shared = temp.appendingPathComponent("shared.raw")
        let alias = temp.appendingPathComponent("shared-vars.fd")
        XCTAssertTrue(FileManager.default.createFile(atPath: shared.path, contents: Data([1])))
        let handle = try FileHandle(forWritingTo: shared)
        try handle.truncate(atOffset: VMLibrary.windowsHVFVarsBytes)
        try handle.close()
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: shared)

        let error = VMLibrary.windowsHVFImportError(targetDiskPath: shared.path, varsPath: alias.path)

        XCTAssertTrue(error?.contains("separate files") == true)
    }

    func testRejectsFIFOMediaWithoutAttemptingToReadIt() throws {
        let temp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: temp) }
        let fifo = temp.appendingPathComponent("disk.raw")
        let vars = temp.appendingPathComponent("vars.fd")
        XCTAssertEqual(Shell.run("/usr/bin/mkfifo", [fifo.path]).code, 0)
        XCTAssertTrue(FileManager.default.createFile(atPath: vars.path, contents: Data()))
        let handle = try FileHandle(forWritingTo: vars)
        try handle.truncate(atOffset: VMLibrary.windowsHVFVarsBytes)
        try handle.close()

        let error = VMLibrary.windowsHVFImportError(targetDiskPath: fifo.path, varsPath: vars.path)

        XCTAssertTrue(error?.contains("readable disk file") == true)
    }

    func testDestinationReservationNeverReusesExistingDirectory() throws {
        let temp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: temp) }
        let existing = temp.appendingPathComponent("collision")
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: existing.appendingPathComponent("user-data"))

        let reserved = try XCTUnwrap(VMLibrary.reserveDestination("Collision", storageBase: temp))
        XCTAssertEqual(reserved.slug, "collision-2")
        XCTAssertTrue(FileManager.default.fileExists(atPath: reserved.root.path))
        XCTAssertEqual(try String(contentsOf: existing.appendingPathComponent("user-data")), "keep")
    }

    func testDestinationReservationProtectsCorruptLibraryRegistration() throws {
        let temp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: temp) }
        let library = temp.appendingPathComponent("registrations", isDirectory: true)
        let storage = temp.appendingPathComponent("external-storage", isDirectory: true)
        let corrupt = library.appendingPathComponent("collision", isDirectory: true)
        try FileManager.default.createDirectory(at: corrupt, withIntermediateDirectories: true)
        let original = Data("{broken-registration".utf8)
        try original.write(to: corrupt.appendingPathComponent("vm.json"))

        let reserved = try XCTUnwrap(VMLibrary.reserveDestination(
            "Collision",
            storageBase: storage,
            libraryRoot: library
        ))

        XCTAssertEqual(reserved.slug, "collision-2")
        XCTAssertEqual(try Data(contentsOf: corrupt.appendingPathComponent("vm.json")), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: storage.appendingPathComponent("collision").path))
    }

    func testDestinationReservationProtectsNormalizedAliasOfNoncanonicalEntry() throws {
        let temp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: temp) }
        let library = temp.appendingPathComponent("registrations", isDirectory: true)
        let storage = temp.appendingPathComponent("external-storage", isDirectory: true)
        let ambiguous = library.appendingPathComponent("safe--vm", isDirectory: true)
        try FileManager.default.createDirectory(at: ambiguous, withIntermediateDirectories: true)

        let reserved = try XCTUnwrap(VMLibrary.reserveDestination(
            "Safe VM",
            storageBase: storage,
            libraryRoot: library
        ))

        XCTAssertEqual(reserved.slug, "safe-vm-2")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ambiguous.path))
    }

    private func makeTempDir() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
