import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfCopyFromWindowsTests: XCTestCase {
    private final class Opener: HvfURLOpener {
        func open(_ url: URL) -> Bool { XCTFail("unexpected open"); return false }
    }

    func testCopyAsPathDownloadsOnceWithoutOpeningOrEnablingIntegration() async throws {
        let f = try HvfRuntimeSessionStoreFixture(), files = FileManager.default
        defer { f.clean() }
        let saved = f.config(); f.save(saved)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let control = URL(fileURLWithPath: session.config.ctlFilePath)
        try files.createDirectory(at: control.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: control)
        try files.createDirectory(at: session.config.runLogURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: session.config.runLogURL)
        session.guestFilesFolder = f.root
        session.guestLinkOpener = Opener()
        session.revealInFinder = { _ in XCTFail("unexpected reveal") }
        session.connectionState = .connected(host: "WIN")
        session.serviceStarted = true
        XCTAssertFalse(HvfVirtualMachineMenuState(session: session).copiesFromWindows)
        session.guestDragOut = true
        XCTAssertTrue(HvfVirtualMachineMenuState(session: session).copiesFromWindows)
        let path = #"C:\Users\Test\Desktop\한 글.txt"#, boot = session.guestBoot
        for invalid in ["relative.txt", "C:\\one\nC:\\two", #"C:\Folder\"#] {
            XCTAssertNotNil(session.copyFromWindows(invalid, boot: boot))
        }
        session.pause = .paused
        XCTAssertNotNil(session.copyFromWindows(path, boot: boot))
        session.pause = .running
        XCTAssertNotNil(session.copyFromWindows(path, boot: boot - 1))
        XCTAssertTrue(try Data(contentsOf: control).isEmpty)
        let previous = f.root.appendingPathComponent("한 글.txt"), copy = f.root.appendingPathComponent("한 글 2.txt")
        try Data("previous".utf8).write(to: previous)
        XCTAssertNil(session.copyFromWindows(" \"\(path)\"\r\n", boot: boot))
        let asked = try XCTUnwrap(session.dragOutAsked)
        XCTAssertNotNil(session.copyFromWindows(path, boot: boot))
        XCTAssertEqual(try String(contentsOf: control, encoding: .utf8),
                       "BVDRAGOUT \(asked.id) \(Data(asked.folder.path.utf8).base64EncodedString()) \(Data(path.utf8).base64EncodedString())\n")
        try files.createDirectory(at: asked.folder.appendingPathComponent("0"), withIntermediateDirectories: true)
        try Data("new".utf8).write(to: asked.folder.appendingPathComponent("0/한 글.txt"))
        try "f 0/한 글.txt\n".write(to: asked.folder.appendingPathComponent("items"), atomically: true, encoding: .utf8)
        session.dragOutReported("BVAGENT DRAGOUT offered \(asked.id) items=1 files=1 bytes=3")
        XCTAssertFalse(files.fileExists(atPath: copy.path))
        session.dragOutReported("BVAGENT DRAGOUT done \(asked.id) files=1 bytes=3 t=1")
        for _ in 0..<200 where !session.guestFilesComing.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(try Data(contentsOf: copy), Data("new".utf8))
        XCTAssertEqual(try Data(contentsOf: previous), Data("previous".utf8))
        XCTAssertTrue(session.dragOutNotice?.contains("한 글 2.txt") == true)
        XCTAssertFalse(session.guestFilesWanted)
        XCTAssertNil(session.copyFromWindows(path, boot: boot))
        session.dragOutReported("BVAGENT DRAGOUT none \(try XCTUnwrap(session.dragOutAsked).id)")
        XCTAssertTrue(session.dragOutNotice?.contains("Check its path") == true)
        XCTAssertNil(session.copyFromWindows(path, boot: boot))
        session.dragOutReported("BVAGENT DRAGOUT failed \(try XCTUnwrap(session.dragOutAsked).id) low-space")
        XCTAssertEqual(session.dragOutNotice, HvfDragOut.failedText("low-space"))
    }
}
