#if canImport(AppKit)
import UniformTypeIdentifiers
import XCTest
@testable import BridgeVMControl

/// "Open Windows files on Mac" (HvfGuestFiles.swift): the menu registration, the probe's `BVAGENT OPENFILE`
/// lines, and what is opened, shown in Finder or ignored. The runtime's copy is written here.
@MainActor
final class HvfGuestFilesTests: XCTestCase {
    private typealias Files = HvfGuestFiles

    @MainActor
    private final class Opener: HvfURLOpener {
        var opened: [URL] = []
        func open(_ url: URL) -> Bool { opened.append(url); return true }
    }

    private func line(_ path: String, at date: Date) -> String {
        "BVAGENT OPENFILE at=\(Int64(date.timeIntervalSince1970 * 1000)) \(Data(path.utf8).base64EncodedString())"
    }

    func testOnlyAFreshLineWithAPlainWindowsPathCounts() {
        let now = Date(timeIntervalSince1970: 1_789_000_000), path = #"C:\Users\b\보고 1.docx"#
        XCTAssertEqual(Files.path(in: line(path, at: now), now: now), path)
        XCTAssertNil(Files.path(in: line(path, at: now.addingTimeInterval(-6)), now: now), "run.log read again")
        XCTAssertNil(Files.path(in: line(path, at: now), now: now, notBefore: now.addingTimeInterval(1)))
        for bad in [#"\\server\x"#, #"C:\"#, "C:\\a\nb", #"C:\a.txt:stream"#, "C:/a", "/etc/passwd"] {
            XCTAssertNil(Files.path(in: line(bad, at: now), now: now), bad)
        }
    }

    func testDocumentsAndMediaOpenAndAnythingThatCanRunDoesNot() throws {
        for ext in ["pdf", "txt", "png", "jpg", "docx", "xlsx", "pptx", "rtf", "mp4", "mp3"] {
            XCTAssertTrue(Files.opensByItself(try XCTUnwrap(UTType(filenameExtension: ext))), ext)
        }
        for ext in ["command", "sh", "py", "app", "pkg", "dmg", "html", "exe", "webloc", "zip", "terminal", "unknown-x"] {
            XCTAssertFalse(Files.opensByItself(UTType(filenameExtension: ext) ?? .data), ext)
        }
    }

    func testAPathInTheSharedFolderIsTheMacsOwnFileAndNeverLeadsOut() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bv-files-\(UUID().uuidString)").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let host = root.appendingPathComponent("share")
        try FileManager.default.createDirectory(at: host.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: host.appendingPathComponent("sub/a.txt"))
        try Data("s".utf8).write(to: root.appendingPathComponent("secret.txt"))
        try FileManager.default.createSymbolicLink(at: host.appendingPathComponent("link.txt"), withDestinationURL: root.appendingPathComponent("secret.txt"))
        func shared(_ path: String) -> URL? { Files.shared(path, guestDir: #"C:\Share"#, hostDir: host.path) }
        XCTAssertEqual(shared(#"c:\share\sub\a.txt"#)?.path, host.appendingPathComponent("sub/a.txt").path)
        for path in [#"C:\Share\..\secret.txt"#, #"C:\Share\link.txt"#, #"C:\Share2\sub\a.txt"#, #"C:\Share\sub"#, #"C:\Share\none.txt"#] {
            XCTAssertNil(shared(path), path)
        }
        XCTAssertNil(Files.shared(#"C:\Share\sub\a.txt"#, guestDir: nil, hostDir: nil))
    }

    func testOpenOnMacNumbersDownloadsPastBrokenFinderLinks() throws {
        let files = FileManager.default, folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        let link = folder.appendingPathComponent("notes.txt")
        try files.createSymbolicLink(atPath: link.path, withDestinationPath: "offline.txt")
        let destination = Files.freeURL("notes.txt", in: folder, taken: [folder.appendingPathComponent("Notes 2.txt").path])
        XCTAssertEqual(destination.lastPathComponent, "notes 3.txt")
        let staged = folder.appendingPathComponent("staged")
        try Data("new".utf8).write(to: staged)
        try HvfDragOutOffer.place(staged, at: destination)
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: link.path), "offline.txt")
        XCTAssertEqual(try Data(contentsOf: destination), Data("new".utf8))
    }

    func testMaximumLengthCopiesAvoidExistingAndIncomingFiles() throws {
        let files = FileManager.default, folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        let text = String(repeating: "文", count: 243), prefix = "ς" + text
        let name = prefix + "e\u{301}x.command" // 255 UTF-16 units; removing two would split the accented e.
        let original = folder.appendingPathComponent(name)
        let equivalent = folder.appendingPathComponent("σ" + text + "éx.command")
        let second = Files.freeURL(name, in: folder, taken: [equivalent.path])
        XCTAssertEqual(second.lastPathComponent, prefix + " 2.command")
        try Data("old".utf8).write(to: original)
        XCTAssertEqual(Files.freeURL(name, in: folder), second)
        let third = Files.freeURL(name, in: folder, taken: [second.path])
        XCTAssertEqual(third.lastPathComponent, prefix + " 3.command")
        try Data("third".utf8).write(to: third, options: .withoutOverwriting)
        try Data("second".utf8).write(to: second, options: .withoutOverwriting)
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "old")
    }

    func testAFileWindowsSendsLandsInDownloadsAndOpens() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), files = FileManager.default; defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let control = URL(fileURLWithPath: session.config.ctlFilePath)
        try files.createDirectory(at: control.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: control)
        let opener = Opener(), downloads = fixture.root.appendingPathComponent("Downloads")
        try files.createDirectory(at: downloads, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: downloads.appendingPathComponent("a.txt"))
        // The same name in a one-way share can have different contents. Open the Windows edit.
        session.config.shareHostDir = downloads.path
        session.config.shareGuestDir = #"C:\d"#
        session.config.shareToWindowsOnly = true
        var revealed: [URL] = []
        session.guestLinkOpener = opener
        session.guestFilesFolder = downloads
        session.revealInFinder = { revealed.append($0) }
        session.connectionState = .connected(host: "WIN")
        session.serviceStarted = true
        session.guestDragOut = true

        session.handle(.unknown(line(#"C:\d\a.txt"#, at: Date())))
        XCTAssertNil(session.dragOutAsked, "off: nothing is asked")
        XCTAssertTrue(session.applyGuestFilesToggle(true) == (true, nil))
        // Two at once: the second is asked for when the first has been answered.
        session.handle(.unknown(line(#"C:\d\a.txt"#, at: Date())))
        session.handle(.unknown(line(#"C:\d\run.command"#, at: Date())))
        for name in ["a.txt", "run.command"] {
            let asked = try XCTUnwrap(session.dragOutAsked, name)
            let sent = try String(contentsOf: control, encoding: .utf8).split(separator: "\n").last { $0.hasPrefix("BVDRAGOUT ") }
            XCTAssertTrue(sent?.hasSuffix(" " + Data("C:\\d\\\(name)".utf8).base64EncodedString()) == true, name)
            try files.createDirectory(at: asked.folder.appendingPathComponent("0"), withIntermediateDirectories: true)
            try Data("new".utf8).write(to: asked.folder.appendingPathComponent("0/\(name)"))
            try "f 0/\(name)\n".write(to: asked.folder.appendingPathComponent("items"), atomically: true, encoding: .utf8)
            session.dragOutReported("BVAGENT DRAGOUT offered \(asked.id) items=1 files=1 bytes=3")
            session.dragOutReported("BVAGENT DRAGOUT done \(asked.id) files=1 bytes=3 t=1")
        }
        for _ in 0..<200 where opener.opened.isEmpty || revealed.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(opener.opened.map(\.lastPathComponent), ["a 2.txt"], "the file already there stays")
        XCTAssertEqual(revealed.map(\.lastPathComponent), ["run.command"], "a script is only shown")
        XCTAssertEqual(try String(contentsOf: downloads.appendingPathComponent("a.txt"), encoding: .utf8), "old")

        // Two files of one name, both offered before either has come.
        var ids: [String] = []
        for (path, text) in [(#"C:\d\b.txt"#, "one"), (#"C:\e\B.txt"#, "two")] {
            session.handle(.unknown(line(path, at: Date())))
            let asked = try XCTUnwrap(session.dragOutAsked), name = String(path.suffix(5))
            try files.createDirectory(at: asked.folder.appendingPathComponent("0"), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: asked.folder.appendingPathComponent("0/\(name)"))
            try "f 0/\(name)\n".write(to: asked.folder.appendingPathComponent("items"), atomically: true, encoding: .utf8)
            session.dragOutReported("BVAGENT DRAGOUT offered \(asked.id) items=1 files=1 bytes=3")
            ids.append(asked.id)
        }
        for id in ids { session.dragOutReported("BVAGENT DRAGOUT done \(id) files=1 bytes=3 t=1") }
        for _ in 0..<100 where opener.opened.count < 3 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(Set(opener.opened.dropFirst().map(\.lastPathComponent)), ["b.txt", "B 2.txt"])

        // A later failure replaces the notice of a file that did come.
        let copied = "“a.txt” is a copy in your Downloads folder."
        func ask(_ name: String, offered: Bool = false) throws -> String {
            session.dragOutNotice = copied
            session.handle(.unknown(line("C:\\d\\\(name)", at: Date())))
            let asked = try XCTUnwrap(session.dragOutAsked)
            if offered {
                try files.createDirectory(at: asked.folder, withIntermediateDirectories: true)
                try "f 0/\(name)\n".write(to: asked.folder.appendingPathComponent("items"), atomically: true, encoding: .utf8)
                session.dragOutReported("BVAGENT DRAGOUT offered \(asked.id) items=1 files=1 bytes=3")
                XCTAssertEqual(session.dragOutNotice, copied, "still coming")
            }
            return asked.id
        }
        session.dragOutReported("BVAGENT DRAGOUT none \(try ask("gone.txt"))")
        XCTAssertEqual(session.dragOutNotice, Files.failed("gone.txt"))
        // Offered and reported done, but it can't be moved to Downloads: its file is missing here.
        session.dragOutReported("BVAGENT DRAGOUT done \(try ask("lost.txt", offered: true)) files=1 bytes=3 t=1")
        for _ in 0..<100 where !session.guestFilesComing.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(session.dragOutNotice, Files.failed("lost.txt"))
        // The reason Windows gave wins over the general sentence, before and after the offer.
        for offered in [false, true] {
            session.dragOutReported("BVAGENT DRAGOUT failed \(try ask("full.txt", offered: offered)) low-space")
            XCTAssertEqual(session.dragOutNotice, HvfDragOut.failedText("low-space"), "offered: \(offered)")
        }
        session.markStopped()
        XCTAssertEqual(library.latestConfiguration(for: saved).openGuestFilesOnMac, true)
    }

    func testTurningOffDropsPendingOpensButKeepsDeliveredFilesAndMacDrags() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), files = FileManager.default; defer { fixture.clean() }
        var saved = fixture.config("guest-files-off"); saved.openGuestFilesOnMac = true; fixture.save(saved)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let control = URL(fileURLWithPath: session.config.ctlFilePath)
        try files.createDirectory(at: control.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: control)
        let opener = Opener()
        var revealed: [URL] = []
        session.guestFilesFolder = fixture.root
        session.guestLinkOpener = opener
        session.revealInFinder = { revealed.append($0) }
        session.connectionState = .connected(host: "WIN")
        session.serviceStarted = true
        session.guestDragOut = true
        defer { session.markStopped() }

        func request(_ name: String) { session.handle(.unknown(line("C:\\d\\\(name)", at: Date()))) }
        func offer(_ name: String) throws -> String {
            let asked = try XCTUnwrap(session.dragOutAsked, name)
            try files.createDirectory(at: asked.folder.appendingPathComponent("0"), withIntermediateDirectories: true)
            try Data("new".utf8).write(to: asked.folder.appendingPathComponent("0/\(name)"))
            try "f 0/\(name)\n".write(to: asked.folder.appendingPathComponent("items"), atomically: true, encoding: .utf8)
            session.dragOutReported("BVAGENT DRAGOUT offered \(asked.id) items=1 files=1 bytes=3")
            return asked.id
        }
        func done(_ id: String) { session.dragOutReported("BVAGENT DRAGOUT done \(id) files=1 bytes=3 t=1") }

        // A refusal to save while stopped leaves even a just-finished copy eligible to open.
        request("kept.txt")
        done(try offer("kept.txt"))
        session.connectionState = .stopped
        let refused = session.applyGuestFilesToggle(false) { _, _ in .notPublished(CocoaError(.fileWriteOutOfSpace)) }
        XCTAssertTrue(refused.isOn)
        XCTAssertNotNil(refused.message)
        session.connectionState = .connected(host: "WIN")
        for _ in 0..<100 where opener.opened.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(opener.opened.map(\.lastPathComponent), ["kept.txt"])

        // A completed transfer may still be moving to Downloads when Windows restarts.
        request("previous-boot.txt")
        done(try offer("previous-boot.txt"))
        session.guestBootChanged()
        session.serviceStarted = true
        session.guestDragOut = true
        for _ in 0..<100 where !session.guestFilesComing.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(opener.opened.map(\.lastPathComponent), ["kept.txt"])

        var drag: HvfDragOutOffer?
        session.askDragOut { drag = $0 }
        let dragID = try offer("drag.txt"), promise = try XCTUnwrap(drag)
        let dropped = fixture.root.appendingPathComponent("dropped.txt")
        var landed = false
        promise.deliver(promise.items[0], to: dropped) { XCTAssertNil($0); landed = true }

        request("old.txt")
        let document = try offer("old.txt")
        request("old.command")
        let script = try offer("old.command")
        request("late.txt")
        request("queued.txt")
        XCTAssertEqual(session.guestFilesWaiting.count, 1)
        done(document) // The move is already scheduled, but its completion hasn't run yet.
        XCTAssertTrue(session.applyGuestFilesToggle(false) == (false, nil))
        XCTAssertTrue(session.applyGuestFilesToggle(true) == (true, nil))
        done(script)
        done(dragID)
        done(try offer("late.txt"))
        XCTAssertNil(session.dragOutAsked?.id, "the queued path must never be requested")
        for _ in 0..<100 where !landed || !session.guestFilesComing.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(landed)
        XCTAssertTrue(session.guestFilesComing.isEmpty)
        XCTAssertEqual(try String(contentsOf: dropped, encoding: .utf8), "new")
        XCTAssertEqual(try String(contentsOf: fixture.root.appendingPathComponent("old.txt"), encoding: .utf8), "new")
        XCTAssertEqual(opener.opened.map(\.lastPathComponent), ["kept.txt"])
        XCTAssertEqual(revealed.map(\.lastPathComponent), [])
    }

    /// An answer during a pause failed the next file unasked and left the rest until some later request.
    func testFilesWaitingAtAPauseAreAskedForInOrderAfterItUnlessTurnedOffOrRestarted() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), files = FileManager.default; defer { fixture.clean() }
        var saved = fixture.config("guest-files-pause"); saved.openGuestFilesOnMac = true; fixture.save(saved)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let control = URL(fileURLWithPath: session.config.ctlFilePath)
        try files.createDirectory(at: control.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: control)
        session.guestFilesFolder = fixture.root
        session.guestLinkOpener = Opener()
        session.revealInFinder = { _ in XCTFail("unexpected reveal") }
        session.connectionState = .connected(host: "WIN")
        session.serviceStarted = true
        session.guestDragOut = true
        defer { session.markStopped() }

        func path(_ name: String) -> String { "C:\\d\\\(name).txt" }
        func request(_ name: String) { session.handle(.unknown(line(path(name), at: Date()))) }
        func none() throws { session.dragOutReported("BVAGENT DRAGOUT none \(try XCTUnwrap(session.dragOutAsked).id)") }
        /// The files Windows was asked for, in order.
        func asked() throws -> [String] {
            try String(contentsOf: control, encoding: .utf8).split(separator: "\n").filter { $0.hasPrefix("BVDRAGOUT ") }.map {
                let data = try XCTUnwrap(Data(base64Encoded: String(try XCTUnwrap($0.split(separator: " ").last))))
                return String(decoding: data, as: UTF8.self)
            }
        }
        /// The first is answered only after the pause was requested; the others wait.
        func pause(with names: [String]) throws {
            names.forEach(request)
            session.pause = .pausing(sentAt: session.ownedStartNow())
            try none()
            XCTAssertNil(session.dragOutAsked)
            XCTAssertEqual(session.guestFilesWaiting, names.dropFirst().map(path))
            XCTAssertEqual(session.dragOutNotice, Files.failed(names[0] + ".txt"), "only the answered file failed")
        }
        func resume() { session.pauseReported("BVPAUSE resumed") }

        try pause(with: ["a", "b", "c"])
        request("d") // logged just before Windows paused
        XCTAssertEqual(try asked(), ["a"].map(path), "nothing is asked for while paused")
        resume()
        XCTAssertEqual(try asked(), ["a", "b"].map(path), "one at a time")
        request("e")
        for _ in 0..<4 { try none() }
        XCTAssertNil(session.dragOutAsked)
        XCTAssertEqual(try asked(), ["a", "b", "c", "d", "e"].map(path))

        // Turned off during the pause, even if it is on again before the end.
        try pause(with: ["off", "off 2"])
        XCTAssertTrue(session.applyGuestFilesToggle(false) == (false, nil))
        XCTAssertTrue(session.applyGuestFilesToggle(true) == (true, nil))
        resume()
        XCTAssertNil(session.dragOutAsked)

        // Reset while paused: the next Windows is never asked for the last one's files.
        try pause(with: ["reset", "reset 2"])
        session.guestBootChanged()
        XCTAssertFalse(session.pause.holdsInput)
        XCTAssertTrue(session.dragOutNotice?.contains(Files.failed("reset.txt")) == true)
        XCTAssertTrue(session.dragOutNotice?.contains("reset 2.txt") == true)
        session.serviceStarted = true
        session.guestDragOut = true
        session.fetchNextGuestFile()
        XCTAssertNil(session.dragOutAsked)
        request("new")
        XCTAssertEqual(try asked(), ["a", "b", "c", "d", "e", "off", "reset", "new"].map(path))
        try none()

        // A stale success notice must not hide an interrupted transfer. Neither request is replayed.
        for (stops, names) in [(false, ["late"]), (true, ["late", "late 2"])] {
            for notice in [nil, "“a.pdf” is a copy in your Downloads folder."] as [String?] {
                session.handle(.unknown("BVSUSPEND saving"))
                XCTAssertEqual(session.pause, .suspending)
                session.dragOutNotice = notice
                names.forEach(request)
                XCTAssertEqual(session.guestFilesWaiting, names.map(path))
                if stops { session.markStopped() } else { session.guestBootChanged() }
                XCTAssertTrue(session.dragOutNotice?.contains(Files.dropped(names.map(path))) == true, "stops: \(stops)")
                if let notice { XCTAssertTrue(session.dragOutNotice?.contains(notice) == true) }
                session.connectionState = .connected(host: "WIN")
                session.serviceStarted = true
                session.guestDragOut = true
                session.fetchNextGuestFile()
                XCTAssertNil(session.dragOutAsked)
            }
        }
        XCTAssertEqual(try asked().last, path("new"))
    }

    /// A file still being saved to Downloads when Windows restarted or stopped ended there without a word.
    func testAFileSavedAfterWindowsWentAwayIsSaidButNeverOpened() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), files = FileManager.default; defer { fixture.clean() }
        var saved = fixture.config("guest-files-late"); saved.openGuestFilesOnMac = true; fixture.save(saved)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let control = URL(fileURLWithPath: session.config.ctlFilePath)
        try files.createDirectory(at: control.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: control)
        let opener = Opener()
        var revealed: [URL] = []
        session.guestFilesFolder = fixture.root
        session.guestLinkOpener = opener
        session.revealInFinder = { revealed.append($0) }
        defer { session.markStopped() }

        /// The save is held until `during` has run, so it always ends after it.
        func save(_ name: String, fails: Bool = false, earlier: String? = nil, during: () -> Void) async throws {
            session.connectionState = .connected(host: "WIN")
            session.serviceStarted = true
            session.guestDragOut = true
            session.dragOutNotice = earlier
            session.handle(.unknown(line("C:\\d\\\(name)", at: Date())))
            let asked = try XCTUnwrap(session.dragOutAsked, name)
            try files.createDirectory(at: asked.folder.appendingPathComponent("0"), withIntermediateDirectories: true)
            try Data("new".utf8).write(to: asked.folder.appendingPathComponent("0/\(name)"))
            try "f 0/\(name)\n".write(to: asked.folder.appendingPathComponent("items"), atomically: true, encoding: .utf8)
            session.dragOutReported("BVAGENT DRAGOUT offered \(asked.id) items=1 files=1 bytes=3")
            let release = DispatchSemaphore(value: 0)
            try XCTUnwrap(session.dragOuts[asked.id]).place = {
                release.wait()
                if fails { throw CocoaError(.fileWriteOutOfSpace) }
                try HvfDragOutOffer.place($0, at: $1)
            }
            session.dragOutReported("BVAGENT DRAGOUT done \(asked.id) files=1 bytes=3 t=1")
            during()
            XCTAssertFalse(session.guestFilesComing.isEmpty, "\(name) is still being saved")
            release.signal()
            for _ in 0..<500 where !session.guestFilesComing.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(session.guestFilesComing.isEmpty, name)
            XCTAssertEqual(files.fileExists(atPath: fixture.root.appendingPathComponent(name).path), !fails, name)
            XCTAssertEqual(opener.opened, [], name)
            XCTAssertEqual(revealed, [], name)
        }
        func restart() {
            session.guestBootChanged()
            session.serviceStarted = true // the next Windows is ready before the save ends
            session.guestDragOut = true
        }

        try await save("restarted.txt", during: restart)
        XCTAssertEqual(session.dragOutNotice, Files.notOpened("restarted.txt"))
        try await save("script.command", earlier: "An earlier notice.", during: restart)
        XCTAssertEqual(session.dragOutNotice, Files.notOpened("script.command"))
        try await save("stopped.txt", during: { session.markStopped() })
        XCTAssertEqual(session.dragOutNotice, Files.notOpened("stopped.txt"))
        try await save("full.txt", fails: true, during: restart)
        XCTAssertEqual(session.dragOutNotice, Files.failed("full.txt"))
        for fails in [false, true] {
            try await save("late-\(fails).txt", fails: fails, during: { restart(); session.dragOutNotice = "A newer notice." })
            XCTAssertEqual(session.dragOutNotice, "A newer notice.", "fails: \(fails)")
        }
        // Turned off, even if it is on again by then: nothing is said.
        try await save("off-on.txt", during: {
            restart()
            XCTAssertTrue(session.applyGuestFilesToggle(false) == (false, nil))
            XCTAssertTrue(session.applyGuestFilesToggle(true) == (true, nil))
        })
        XCTAssertNil(session.dragOutNotice)
        try await save("off.txt", during: { restart(); XCTAssertTrue(session.applyGuestFilesToggle(false) == (false, nil)) })
        XCTAssertNil(session.dragOutNotice)
    }

    func testTheMenuIsAddedForThisUserAtAgentStartAndRemovedOnceWhenTurnedOff() throws {
        for command in Files.registerCommands + [Files.removeCommand] {
            let cmdLine = #""C:\Windows\system32\cmd.exe" /c ""# + command + "\""
            XCTAssertTrue(cmdLine.count <= 8_191, "\(cmdLine.count) characters")
        }
        let fixture = try HvfRuntimeSessionStoreFixture(); defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let control = URL(fileURLWithPath: session.config.ctlFilePath)
        try FileManager.default.createDirectory(at: control.deletingLastPathComponent(), withIntermediateDirectories: true)
        let ours = Files.registerCommands + [Files.removeCommand, HvfGuestLinks.watchCommand]
        func sent() throws -> [String] {
            try String(contentsOf: control, encoding: .utf8).split(separator: "\n").map(String.init).filter(ours.contains)
        }
        session.connectionState = .booting
        defer { session.markStopped() }
        session.handle(.serviceStart(tMs: 1))
        XCTAssertEqual(try sent(), [], "never set: nothing")
        XCTAssertTrue(session.applyGuestFilesToggle(true) == (true, nil))
        XCTAssertEqual(try sent(), Files.registerCommands + [HvfGuestLinks.watchCommand])
        XCTAssertTrue(session.applyGuestFilesToggle(false) == (false, nil))
        session.handle(.serviceStart(tMs: 2))
        XCTAssertEqual(try sent().last, Files.removeCommand)
        XCTAssertEqual(try sent().filter { $0 == Files.removeCommand }.count, 1)
    }
}
#endif
