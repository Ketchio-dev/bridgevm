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

        // A Guest Tools restart is not a Windows reboot. The queued request must still end.
        XCTAssertNil(session.copyFromWindows(path, boot: boot))
        let pending = try XCTUnwrap(session.dragOutAsked).id
        session.handle(.unknown("BVAGENT re-READY WIN v3-share2 dragout t=0"))
        session.handle(.unknown("BVAGENT DRAGOUT failed \(pending) agent-restarted"))
        XCTAssertNil(session.dragOutAsked)
        XCTAssertTrue(session.dragOutNotice?.contains("Guest Tools restarted") == true)
        XCTAssertNil(session.copyFromWindows(path, boot: boot))
        let retry = try XCTUnwrap(session.dragOutAsked).id
        XCTAssertNotEqual(retry, pending)
        session.dragOutReported("BVAGENT DRAGOUT none \(retry)")
    }

    /// The result went unsaid once “Copying…” was closed or an Open on Mac notice had replaced it.
    func testTheResultIsSaidAfterItsProgressWasClosedOrReplacedUnlessWindowsRestarted() async throws {
        let f = try HvfRuntimeSessionStoreFixture(), files = FileManager.default
        defer { f.clean() }
        let saved = f.config(); f.save(saved)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        for url in [URL(fileURLWithPath: session.config.ctlFilePath), session.config.runLogURL] {
            try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
        }
        session.guestFilesFolder = f.root
        session.guestLinkOpener = Opener()
        session.connectionState = .connected(host: "WIN")
        defer { session.markStopped() }

        /// Asks for the file, offered when `offered`; then its progress notice gives way to `notice`.
        func ask(offered: Bool, arrives: Bool = false, then notice: String?) throws -> String {
            session.serviceStarted = true
            session.guestDragOut = true
            XCTAssertNil(session.copyFromWindows(#"C:\d\a.txt"#, boot: session.guestBoot))
            let asked = try XCTUnwrap(session.dragOutAsked)
            if offered {
                try files.createDirectory(at: asked.folder.appendingPathComponent("0"), withIntermediateDirectories: true)
                if arrives { try Data("new".utf8).write(to: asked.folder.appendingPathComponent("0/a.txt")) }
                try "f 0/a.txt\n".write(to: asked.folder.appendingPathComponent("items"), atomically: true, encoding: .utf8)
                session.dragOutReported("BVAGENT DRAGOUT offered \(asked.id) items=1 files=1 bytes=3")
            }
            XCTAssertTrue(session.dragOutNotice?.hasPrefix("Copying") == true)
            session.dragOutNotice = notice
            return asked.id
        }
        func moved() async throws {
            for _ in 0..<200 where !session.guestFilesComing.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        }
        for notice in [nil, "“b.txt” is a copy in your Downloads folder."] as [String?] {
            session.dragOutReported("BVAGENT DRAGOUT none \(try ask(offered: false, then: notice))")
            XCTAssertTrue(session.dragOutNotice?.contains("Check its path") == true, "never sent")
            session.dragOutReported("BVAGENT DRAGOUT done \(try ask(offered: true, arrives: true, then: notice)) files=1 bytes=3 t=1")
            try await moved()
            XCTAssertTrue(session.dragOutNotice?.hasPrefix("Copied “a") == true, "copied")
            session.dragOutReported("BVAGENT DRAGOUT done \(try ask(offered: true, then: notice)) files=1 bytes=3 t=1")
            try await moved()
            XCTAssertTrue(session.dragOutNotice?.hasPrefix("Couldn’t save") == true, "not moved")
            for offered in [false, true] {
                session.dragOutReported("BVAGENT DRAGOUT failed \(try ask(offered: offered, then: notice)) low-space")
                XCTAssertEqual(session.dragOutNotice, HvfDragOut.failedText("low-space"), "the reason wins")
                _ = try ask(offered: offered, then: notice)
                session.guestBootChanged()
                XCTAssertEqual(session.dragOutNotice, notice, "Windows restarted")
            }
        }
    }

    /// A restart or stop before the file came blamed its path, or the Downloads folder and the Mac's free space.
    func testARestartOrStopBeforeTheFileCameIsNotBlamedOnItsPathOrDownloads() throws {
        let f = try HvfRuntimeSessionStoreFixture(), files = FileManager.default
        defer { f.clean() }
        let saved = f.config(); f.save(saved)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        for url in [URL(fileURLWithPath: session.config.ctlFilePath), session.config.runLogURL] {
            try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
        }
        session.guestFilesFolder = f.root
        session.guestLinkOpener = Opener()
        session.revealInFinder = { _ in XCTFail("unexpected reveal") }
        defer { session.markStopped() }
        for stops in [false, true] {
            for offered in [false, true] {
                session.connectionState = .connected(host: "WIN")
                session.serviceStarted = true
                session.guestDragOut = true
                XCTAssertNil(session.copyFromWindows(#"C:\d\a.txt"#, boot: session.guestBoot))
                let asked = try XCTUnwrap(session.dragOutAsked)
                if offered {
                    try files.createDirectory(at: asked.folder, withIntermediateDirectories: true)
                    try "f 0/a.txt\n".write(to: asked.folder.appendingPathComponent("items"), atomically: true, encoding: .utf8)
                    session.dragOutReported("BVAGENT DRAGOUT offered \(asked.id) items=1 files=1 bytes=3")
                }
                if stops { session.markStopped() } else { session.handle(.unknown(HvfGuestResetRecord.processRecreation)) }
                XCTAssertTrue(session.dragOutNotice?.hasPrefix("Windows stopped or restarted") == true,
                              "stops: \(stops), offered: \(offered), said: \(session.dragOutNotice ?? "nothing")")
                XCTAssertNil(session.dragOutAsked)
                XCTAssertTrue(session.dragOuts.isEmpty)
                XCTAssertTrue(session.guestFilesComing.isEmpty, "another copy can start")
                XCTAssertFalse(files.fileExists(atPath: f.root.appendingPathComponent("a.txt").path))
            }
        }
    }

    /// The copy reached the Mac and is being saved when the VM stops: Quit waits, and the notice says how it ended.
    func testQuitWaitsWhileTheFileIsSavedAndTheResultIsStillSaid() async throws {
        let f = try HvfRuntimeSessionStoreFixture(), files = FileManager.default
        defer { f.clean() }
        let saved = f.config(); f.save(saved)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        for url in [URL(fileURLWithPath: session.config.ctlFilePath), session.config.runLogURL] {
            try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
        }
        session.guestFilesFolder = f.root
        session.connectionState = .connected(host: "WIN")
        session.serviceStarted = true
        session.guestDragOut = true
        XCTAssertNil(session.copyFromWindows(#"C:\d\a.txt"#, boot: session.guestBoot))
        let asked = try XCTUnwrap(session.dragOutAsked)
        try files.createDirectory(at: asked.folder.appendingPathComponent("0"), withIntermediateDirectories: true)
        try Data("new".utf8).write(to: asked.folder.appendingPathComponent("0/a.txt"))
        try "f 0/a.txt\n".write(to: asked.folder.appendingPathComponent("items"), atomically: true, encoding: .utf8)
        session.dragOutReported("BVAGENT DRAGOUT offered \(asked.id) items=1 files=1 bytes=3")
        let release = DispatchSemaphore(value: 0)
        try XCTUnwrap(session.dragOuts[asked.id]).place = { release.wait(); try HvfDragOutOffer.place($0, at: $1) }
        session.dragOutReported("BVAGENT DRAGOUT done \(asked.id) files=1 bytes=3 t=1")
        session.markStopped()

        var replies: [Bool] = []
        let termination = ControlAppTermination(sessions: { [session] }, presenter: .init(
            confirmQuit: { _ in XCTFail("asked"); return .cancel },
            decideAtDeadline: { _, _, _ in XCTFail("asked"); return .keepWaiting }), reply: { replies.append($0) })
        XCTAssertEqual(termination.shouldTerminate(reason: .user), .terminateLater)
        termination.poll()
        XCTAssertEqual(replies, [])
        release.signal()
        for _ in 0..<500 where HvfDragOutOffer.savingFiles { try await Task.sleep(for: .milliseconds(10)) }
        termination.poll()
        XCTAssertEqual(replies, [true])
        XCTAssertEqual(try String(contentsOf: f.root.appendingPathComponent("a.txt"), encoding: .utf8), "new")
        XCTAssertEqual(session.dragOutNotice, "Copied “a.txt” to Downloads on your Mac.")
    }
}
