import Foundation
import XCTest
@testable import BridgeVMControl

/// Staging copies only regular files and folders, never through a symlink, under guest-safe names.
final class HvfFileDropStagingTests: XCTestCase {
    private func scratch() throws -> URL {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("bvdrop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    func testOnlyRegularFilesAndFoldersAreStagedAndSymlinksAreNeverFollowed() throws {
        let base = try scratch()
        defer { try? FileManager.default.removeItem(at: base) }
        let fm = FileManager.default
        let folder = base.appendingPathComponent("source/My Folder")
        try fm.createDirectory(at: folder.appendingPathComponent("inner"), withIntermediateDirectories: true)
        try Data("hi".utf8).write(to: folder.appendingPathComponent("inner/a.txt"))
        try Data("x".utf8).write(to: folder.appendingPathComponent("CON.txt"))
        try Data().write(to: folder.appendingPathComponent(".DS_Store"))
        let outside = base.appendingPathComponent("outside")
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: outside.appendingPathComponent("secret.txt"))
        try fm.createSymbolicLink(at: folder.appendingPathComponent("escape"), withDestinationURL: outside)
        try fm.createSymbolicLink(at: folder.appendingPathComponent("inner/up.txt"),
                                  withDestinationURL: folder.appendingPathComponent("CON.txt"))
        let droppedLink = base.appendingPathComponent("source/link-to-outside")
        try fm.createSymbolicLink(at: droppedLink, withDestinationURL: outside)
        let decomposed = "자모.txt".decomposedStringWithCanonicalMapping
        let nfdFile = base.appendingPathComponent("source").appendingPathComponent(decomposed)
        try Data("nfd".utf8).write(to: nfdFile)

        let staging = base.appendingPathComponent("staging")
        let summary = try HvfFileDropStaging.stage([folder, droppedLink, nfdFile], into: staging)

        XCTAssertEqual(summary.files, 3)
        XCTAssertEqual(summary.folders, 2)
        XCTAssertEqual(summary.skipped, 3) // escape, inner/up.txt and the dropped link itself
        XCTAssertEqual(summary.bytes, 6)
        XCTAssertEqual(summary.cloned, 3) // the temporary directory is one APFS volume
        let staged = try fm.subpathsOfDirectory(atPath: staging.path).sorted()
        XCTAssertEqual(staged, ["My Folder", "My Folder/_CON.txt", "My Folder/inner", "My Folder/inner/a.txt", "자모.txt"])
        let stagedNFD = try fm.contentsOfDirectory(atPath: staging.path).first { $0.hasSuffix(".txt") }
        XCTAssertEqual(stagedNFD.map { Array($0.unicodeScalars) },
                       Array("자모.txt".precomposedStringWithCanonicalMapping.unicodeScalars))
        XCTAssertEqual(try Data(contentsOf: staging.appendingPathComponent("My Folder/inner/a.txt")), Data("hi".utf8))
    }

    func testLinuxKeepsNamesInNFCAndNumbersCaseInsensitiveCollisions() throws {
        let base = try scratch()
        defer { try? FileManager.default.removeItem(at: base) }
        let fm = FileManager.default
        let first = base.appendingPathComponent("a/AUX?"), second = base.appendingPathComponent("b/aux?")
        for folder in [first, second] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let hidden = ".한글?.txt"
        try Data("one".utf8).write(to: first.appendingPathComponent(hidden.decomposedStringWithCanonicalMapping))
        try Data().write(to: first.appendingPathComponent(".DS_Store"))
        try fm.createSymbolicLink(at: first.appendingPathComponent("link"), withDestinationURL: base)
        let staging = base.appendingPathComponent("staging")
        let items = [first, second, first.appendingPathComponent("..")]
        let summary = try HvfFileDropStaging.stage(items, into: staging, linux: true)
        XCTAssertEqual(summary.skipped, 2) // the link and the parent reference
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: staging.path).sorted(), ["AUX?", "aux? (2)"])
        let entries = try fm.contentsOfDirectory(atPath: staging.appendingPathComponent("AUX?").path)
        XCTAssertEqual(entries.map { Array($0.utf8) }, [Array(hidden.utf8)])
    }

    func testFinderLockedFileDoesNotLeaveAnUndeletableDrop() throws {
        let base = try scratch(), files = FileManager.default
        let source = base.appendingPathComponent("locked.txt"), staging = base.appendingPathComponent("stage")
        let copy = staging.appendingPathComponent(source.lastPathComponent)
        defer {
            _ = chflags(source.path, 0)
            _ = chflags(copy.path, 0)
            try? files.removeItem(at: base)
        }
        try Data("locked".utf8).write(to: source)
        XCTAssertEqual(chflags(source.path, UInt32(UF_IMMUTABLE)), 0)
        let summary = try HvfFileDropStaging.stage([source], into: staging)
        XCTAssertEqual(summary.files, 1)
        XCTAssertEqual(try Data(contentsOf: copy), Data("locked".utf8))
        try files.removeItem(at: staging)
        XCTAssertEqual(try files.attributesOfItem(atPath: source.path)[.immutable] as? Bool, true)
        XCTAssertEqual(try Data(contentsOf: source), Data("locked".utf8))
    }

    func testAPlainCopyStandsInWhenTheVolumeCannotClone() throws {
        let base = try scratch()
        defer { try? FileManager.default.removeItem(at: base) }
        let volume = ProcessInfo.processInfo.environment["BRIDGEVM_TEST_SECOND_VOLUME"]
            ?? ProcessInfo.processInfo.environment["BRIDGEVM_TEST_EXFAT_VOLUME"]
        let source = volume.map { URL(fileURLWithPath: $0).appendingPathComponent(UUID().uuidString) } ?? base
        if volume != nil { try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false) }
        defer { if volume != nil { try? FileManager.default.removeItem(at: source) } }
        let file = source.appendingPathComponent("video.mov")
        try Data("abc".utf8).write(to: file)
        let staging = base.appendingPathComponent("staging")
        let summary = try HvfFileDropStaging.stage([file], into: staging, clone: {
            volume != nil && HvfFileDropStaging.cloneFile($0, $1)
        })
        XCTAssertEqual(summary.cloned, 0)
        XCTAssertEqual(summary.copied, 1)
        XCTAssertEqual(try Data(contentsOf: staging.appendingPathComponent("video.mov")), Data("abc".utf8))
    }

    func testAnEditWhileMeasuringADropDoesNotBypassTheFreeSpaceCheck() throws {
        let base = try scratch()
        defer { try? FileManager.default.removeItem(at: base) }
        let movie = base.appendingPathComponent("movie.mov"), note = base.appendingPathComponent("note.txt")
        try Data("ok".utf8).write(to: note)
        for linux in [false, true] {
            let staging = base.appendingPathComponent("staging-\(linux)")
            try Data("old".utf8).write(to: movie)
            let free = HvfFileDropStaging.margin + (linux ? 10 : 5)
            let summary = try HvfFileDropStaging.stage([movie, note], into: staging, linux: linux, free: free) { path, _ in
                // The first file is waiting for a plain copy while the second is measured.
                if path == note.path { XCTAssertEqual(truncate(movie.path, 65536), 0) }
                return false
            }
            XCTAssertEqual(summary.firstUnreadable, "movie.mov")
            XCTAssertEqual(summary.files, 1)
            XCTAssertEqual(summary.bytes, 2)
            XCTAssertFalse(FileManager.default.fileExists(atPath: staging.appendingPathComponent("movie.mov").path))
            XCTAssertEqual(try Data(contentsOf: staging.appendingPathComponent("note.txt")), Data("ok".utf8))
        }
    }

    func testAReplacementWithTheSameSizeIsNotTheFileThatWasDropped() throws {
        let base = try scratch()
        defer { try? FileManager.default.removeItem(at: base) }
        let file = base.appendingPathComponent("draft.txt"), staging = base.appendingPathComponent("staging")
        try Data("old".utf8).write(to: file)
        let summary = try HvfFileDropStaging.stage([file], into: staging) { _, _ in
            do { try Data("new".utf8).write(to: file, options: .atomic) } catch { XCTFail("\(error)") }
            return false
        }
        XCTAssertEqual(summary.firstUnreadable, "draft.txt")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.path), [])
        XCTAssertEqual(try Data(contentsOf: file), Data("new".utf8))
    }

    /// A whole USB drive holds root-only .Trashes and .Spotlight-V100 folders; a project folder can hold a
    /// root-owned file. Those are left out and counted; the rest is copied, cloned or not.
    func testFoldersAndFilesTheMacCannotReadAreSkippedAndTheRestIsCopied() throws {
        let base = try scratch()
        let folder = base.appendingPathComponent("USB")
        let locked = folder.appendingPathComponent(".Trashes"), secret = folder.appendingPathComponent("secret.txt")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try Data("t".utf8).write(to: locked.appendingPathComponent("old.txt"))
        try Data("s".utf8).write(to: secret)
        try Data("ok".utf8).write(to: folder.appendingPathComponent("photo.jpg"))
        chmod(locked.path, 0); chmod(secret.path, 0)
        defer {
            chmod(locked.path, 0o700); chmod(secret.path, 0o600)
            try? FileManager.default.removeItem(at: base)
        }
        for clone in [true, false] {
            let staging = base.appendingPathComponent("staging-\(clone)")
            let summary = clone ? try HvfFileDropStaging.stage([folder], into: staging)
                : try HvfFileDropStaging.stage([folder], into: staging, clone: { _, _ in false })
            XCTAssertEqual(summary.files, 1, "clone \(clone)")
            XCTAssertEqual(summary.folders, 1)
            XCTAssertEqual(summary.unreadable, 2)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.appendingPathComponent("USB").path), ["photo.jpg"])
        }
    }

    func testTwoDroppedItemsWithOneWindowsNameBothLand() throws {
        let base = try scratch()
        defer { try? FileManager.default.removeItem(at: base) }
        let first = base.appendingPathComponent("a/note:1.txt")
        let second = base.appendingPathComponent("b/note_1.txt")
        for url in [first, second] {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(url.path.utf8).write(to: url)
        }
        let staging = base.appendingPathComponent("staging")
        _ = try HvfFileDropStaging.stage([first, second], into: staging)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.path).sorted(),
                       ["note_1 (2).txt", "note_1.txt"])
    }

    func testMaximumLengthFilesAndFoldersKeepBothPayloadsForEachGuest() throws {
        let base = try scratch()
        defer { try? FileManager.default.removeItem(at: base) }
        let prefix = String(repeating: "文", count: 246)
        let file = prefix + "😀abc.txt" // 255 UTF-16 units; the Windows suffix cuts into the emoji.
        let folder = String(repeating: "d", count: 255)
        let child = "CON." + String(repeating: "x", count: 247) + ".txt" // Windows adds a leading underscore.
        var items = [URL]()
        for label in ["a", "b"] {
            let source = base.appendingPathComponent(label)
            let directory = source.appendingPathComponent(folder)
            let document = source.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(label.utf8).write(to: document)
            try Data(label.utf8).write(to: directory.appendingPathComponent(child))
            items += [document, directory]
        }
        for linux in [false, true] {
            let staging = base.appendingPathComponent("stage-\(linux)")
            let summary = try HvfFileDropStaging.stage(items, into: staging, linux: linux)
            XCTAssertEqual(summary.files, 4)
            XCTAssertEqual(summary.folders, 2)
            let first = linux ? String(repeating: "文", count: 83) + ".txt" : file
            let second = (linux ? String(repeating: "文", count: 82) : prefix) + " (2).txt"
            let nested = linux ? child : "_CON." + String(repeating: "x", count: 246) + ".txt"
            for (label, name, directory) in [("a", first, folder), ("b", second, String(folder.dropLast(4)) + " (2)")] {
                let childURL = staging.appendingPathComponent(directory).appendingPathComponent(nested)
                XCTAssertEqual(try Data(contentsOf: staging.appendingPathComponent(name)), Data(label.utf8))
                XCTAssertEqual(try Data(contentsOf: childURL), Data(label.utf8))
            }
        }
    }

    func testAFolderHoldingTheStagingFolderIsCopiedWithoutItsOwnStaging() throws {
        let base = try scratch()
        defer { try? FileManager.default.removeItem(at: base) }
        let home = base.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home.appendingPathComponent("vm/metadata"), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: home.appendingPathComponent("a.txt"))
        // The user drops their home folder, which holds the VM bundle and so the staging folder.
        let staging = home.appendingPathComponent("vm/metadata/drops/job")
        let summary = try HvfFileDropStaging.stage([home], into: staging)
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: staging.path).sorted(),
                       ["home", "home/a.txt", "home/vm", "home/vm/metadata"])
        XCTAssertEqual(summary.files, 1)
    }
}
