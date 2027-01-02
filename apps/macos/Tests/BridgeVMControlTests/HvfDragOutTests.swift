import XCTest
@testable import BridgeVMControl

/// A drag out of Windows as the app drives it: the control line, the runtime's `BVAGENT DRAGOUT` lines, and the
/// promised files. The runtime's folder is written here.
@MainActor
final class HvfDragOutTests: XCTestCase {
    private func ask(_ session: HvfEngineSession) throws -> (id: String, folder: URL, offer: () -> HvfDragOutOffer?) {
        var offer: HvfDragOutOffer?
        session.askDragOut { offer = $0 }
        let asked = try XCTUnwrap(session.dragOutAsked)
        let line = try String(contentsOfFile: session.config.ctlFilePath, encoding: .utf8).split(separator: "\n").last
        XCTAssertEqual(line.map(String.init), "BVDRAGOUT \(asked.id) \(Data(asked.folder.path.utf8).base64EncodedString())")
        try FileManager.default.createDirectory(at: asked.folder.appendingPathComponent("0/Photos"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: asked.folder.appendingPathComponent("1"), withIntermediateDirectories: true)
        try "d 0/Photos\nf 1/é.txt\n".write(to: asked.folder.appendingPathComponent("items"), atomically: true, encoding: .utf8)
        return (asked.id, asked.folder, { offer })
    }

    func testDraggedItemsArePromisedAndLandOnceTheyHaveCome() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), files = FileManager.default; defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        try files.createDirectory(at: URL(fileURLWithPath: session.config.ctlFilePath).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: URL(fileURLWithPath: session.config.ctlFilePath))
        session.connectionState = .connected(host: "WIN")
        session.serviceStarted = true
        session.askDragOut { XCTAssertNil($0) } // an agent without DRAGOUT is never asked
        XCTAssertNil(session.dragOutAsked)
        session.guestDragOut = HvfDragOut.advertised("WIN v3-share2 appwindows dragout agent=1")

        let first = try ask(session)
        session.dragOutReported("BVAGENT DRAGOUT offered \(first.id) items=2 files=2 bytes=5")
        let offer = try XCTUnwrap(first.offer())
        XCTAssertEqual(offer.items.map(\.name), ["Photos", "é.txt"])
        XCTAssertEqual(offer.items.map(\.type), [.folder, .plainText])
        let out = fixture.root.appendingPathComponent("é.txt"), folder = fixture.root.appendingPathComponent("Photos")
        var landed = 0
        offer.deliver(offer.items[1], to: out) { XCTAssertNil($0); landed += 1 }
        XCTAssertFalse(files.fileExists(atPath: out.path), "its bytes are still coming")
        try Data("hello".utf8).write(to: first.folder.appendingPathComponent("1/é.txt"))
        session.dragOutReported("BVAGENT DRAGOUT done \(first.id) files=2 bytes=5 t=1")
        for _ in 0..<500 where landed < 1 { try await Task.sleep(nanoseconds: 10_000_000) }
        // Another drag meanwhile: the item Finder has not asked for yet stays.
        session.askDragOut { XCTAssertNil($0) }
        session.dragOutReported("BVAGENT DRAGOUT none \(try XCTUnwrap(session.dragOutAsked).id)")
        offer.deliver(offer.items[0], to: folder) { XCTAssertNil($0); landed += 1 }
        for _ in 0..<500 where landed < 2 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(landed, 2)
        XCTAssertEqual(try String(contentsOf: out, encoding: .utf8), "hello")
        XCTAssertTrue(files.fileExists(atPath: folder.path))
        XCTAssertFalse(files.fileExists(atPath: first.folder.path))

        // Dropped nowhere: the runtime stops copying and nothing stays.
        let second = try ask(session)
        session.dragOutReported("BVAGENT DRAGOUT offered \(second.id) items=2 files=2 bytes=5")
        let cancelled = try XCTUnwrap(second.offer())
        var replies = 0
        cancelled.deliver(cancelled.items[1], to: out) { XCTAssertNotNil($0); replies += 1 }
        session.cancelDragOut(cancelled)
        session.dragOutReported("BVAGENT DRAGOUT done \(second.id)")
        XCTAssertEqual(replies, 1)
        XCTAssertEqual(try String(contentsOf: out, encoding: .utf8), "hello")
        XCTAssertTrue(try String(contentsOfFile: session.config.ctlFilePath, encoding: .utf8).hasSuffix("BVDRAGOUT cancel \(second.id)\n"))
        XCTAssertFalse(files.fileExists(atPath: second.folder.path))

        // A copy that fails after the drop tells Finder and the user; a drag without files says nothing.
        let third = try ask(session)
        session.dragOutReported("BVAGENT DRAGOUT offered \(third.id) items=2 files=2 bytes=5")
        var refused = false
        let failing = try XCTUnwrap(third.offer())
        failing.deliver(failing.items[1], to: out) { XCTAssertNotNil($0); refused = true }
        session.dragOutReported("BVAGENT DRAGOUT failed \(third.id) low-space")
        for _ in 0..<500 where !refused { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(refused)
        XCTAssertEqual(session.dragOutNotice, HvfDragOut.failedText("low-space"))
        session.dragOutNotice = nil
        let fourth = try ask(session)
        session.dragOutReported("BVAGENT DRAGOUT none \(fourth.id)")
        XCTAssertNil(fourth.offer())
        XCTAssertNil(session.dragOutNotice)
    }

    func testOpenOnMacBeforeFinderRequestsTheFirstPromise() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture(); defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let out = fixture.root.appendingPathComponent("dropped.txt"), folder: URL
        var provider: NSFilePromiseProvider?
        do {
            let library = fixture.library(probe: HvfClipboardSyncProbe())
            let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
            let control = URL(fileURLWithPath: session.config.ctlFilePath)
            try FileManager.default.createDirectory(at: control.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: control)
            session.connectionState = .connected(host: "WIN")
            session.serviceStarted = true
            session.guestDragOut = true
            let drag = try ask(session)
            folder = drag.folder
            session.dragOutReported("BVAGENT DRAGOUT offered \(drag.id)")
            let offer = try XCTUnwrap(drag.offer()), item = offer.items[1]
            let promise = HvfDragOutPromise(offer: offer, item: item)
            provider = NSFilePromiseProvider(fileType: item.type.identifier, delegate: promise)
            provider?.userInfo = promise
            try Data("dragged".utf8).write(to: item.staged)
            session.dragOutReported("BVAGENT DRAGOUT done \(drag.id)")

            session.guestFilesWaiting.append(#"C:\other.txt"#)
            session.fetchNextGuestFile()
            session.dragOutReported("BVAGENT DRAGOUT none \(try XCTUnwrap(session.dragOutAsked).id)")
            session.markStopped()
        }
        // Only the provider remains. Finder takes the text but never asks for Photos.
        let landed = expectation(description: "promised file")
        if let provider {
            provider.delegate?.filePromiseProvider(provider, writePromiseTo: out) { error in
                XCTAssertNil(error); landed.fulfill()
            }
        }
        await fulfillment(of: [landed], timeout: 5)
        XCTAssertEqual(try String(contentsOf: out, encoding: .utf8), "dragged")
        provider = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    /// Files of one name from two Windows folders (a search result), dropped into one Mac folder, both land.
    func testFilesOfOneNameBothLand() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bv-same-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let staged = root.appendingPathComponent("staged"), to = root.appendingPathComponent("to")
        try FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)
        for (n, name) in ["same.txt", "Same.txt", "same 2.txt"].enumerated() {
            try FileManager.default.createDirectory(at: staged.appendingPathComponent("\(n)"), withIntermediateDirectories: true)
            try "\(n)".write(to: staged.appendingPathComponent("\(n)/\(name)"), atomically: true, encoding: .utf8)
        }
        try "f 0/same.txt\nf 1/Same.txt\nf 2/same 2.txt\n".write(to: staged.appendingPathComponent("items"), atomically: true, encoding: .utf8)
        let offer = try XCTUnwrap(HvfDragOutOffer(id: "same", folder: staged))
        let landed = expectation(description: "landed")
        landed.expectedFulfillmentCount = 3
        for item in offer.items { offer.deliver(item, to: to.appendingPathComponent(item.name)) { XCTAssertNil($0); landed.fulfill() } }
        offer.finish(.success(()))
        wait(for: [landed], timeout: 20)
        let files = try FileManager.default.contentsOfDirectory(at: to, includingPropertiesForKeys: nil)
        XCTAssertEqual(try files.map { try String(contentsOf: $0, encoding: .utf8) }.sorted(), ["0", "1", "2"])
    }

    /// On another volume the move is a copy, which a quit or a full drive can cut short.
    func testACopyToAnotherVolumeHasItsFinalNameOnlyOnceItIsWhole() throws {
        let files = FileManager.default, root = files.temporaryDirectory.appendingPathComponent("bv-place-\(UUID().uuidString)")
        defer { try? files.removeItem(at: root) }
        let to = root.appendingPathComponent("to")
        try files.createDirectory(at: to, withIntermediateDirectories: true)
        let staged = root.appendingPathComponent("a.txt"), final = to.appendingPathComponent("a.txt")
        let otherVolume = { (from: URL, to: URL) in
            if from == staged { throw POSIXError(.EXDEV) }
            try HvfDragOutOffer.rename(from, to)
        }
        try Data("whole".utf8).write(to: staged)
        var partial: URL?
        XCTAssertThrowsError(try HvfDragOutOffer.place(staged, at: final, rename: otherVolume) { _, target in
            partial = target
            try Data("wh".utf8).write(to: target)
            XCTAssertEqual(try files.contentsOfDirectory(atPath: to.path), [], "still copying")
            throw POSIXError(.ENOSPC)
        })
        XCTAssertEqual(try files.contentsOfDirectory(atPath: to.path), [], "a failed copy")
        XCTAssertFalse(files.fileExists(atPath: try XCTUnwrap(partial).path))
        try HvfDragOutOffer.place(staged, at: final, rename: otherVolume)
        XCTAssertEqual(try String(contentsOf: final, encoding: .utf8), "whole")
        XCTAssertFalse(files.fileExists(atPath: staged.path))

        for rename in [HvfDragOutOffer.rename, otherVolume] {
            try Data("other".utf8).write(to: staged)
            XCTAssertThrowsError(try HvfDragOutOffer.place(staged, at: final, rename: rename))
            XCTAssertEqual(try String(contentsOf: final, encoding: .utf8), "whole", "never replaced")
        }
    }

    func testADriveWithoutExclusiveRenameAcceptsOneCopyAndKeepsTheWinner() throws {
        let files = FileManager.default, root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let staged = root.appendingPathComponent("staged"), output = root.appendingPathComponent("report.txt")
        let unsupported = { (_: URL, _: URL) throws -> Void in throw POSIXError(.ENOTSUP) }
        try Data("first".utf8).write(to: staged)
        try HvfDragOutOffer.place(staged, at: output, rename: unsupported)
        XCTAssertFalse(files.fileExists(atPath: staged.path))
        try Data("second".utf8).write(to: staged)
        XCTAssertThrowsError(try HvfDragOutOffer.place(staged, at: output, rename: unsupported))
        XCTAssertEqual(try Data(contentsOf: output), Data("first".utf8))
        XCTAssertEqual(try Data(contentsOf: staged), Data("second".utf8))

        // The same rule applies to a dropped folder: never merge it with an existing one.
        try files.removeItem(at: staged)
        try files.removeItem(at: output)
        try files.createDirectory(at: staged, withIntermediateDirectories: false)
        try Data([1]).write(to: staged.appendingPathComponent("file"))
        try files.createDirectory(at: output, withIntermediateDirectories: false)
        XCTAssertThrowsError(try HvfDragOutOffer.place(staged, at: output, rename: unsupported))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: output.path), [])
        try files.removeItem(at: output)
        let folderID = try XCTUnwrap(NativeRuntimeFileIdentity(directoryAt: staged.path))
        try HvfDragOutOffer.place(staged, at: output, rename: unsupported)
        XCTAssertEqual(NativeRuntimeFileIdentity(directoryAt: output.path), folderID, "move the complete tree, not its files one by one")
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("file")), Data([1]))
    }

    func testPromisedFileKeepsQuarantineOnTheDestinationDrive() throws {
        let files = FileManager.default
        let volume = ProcessInfo.processInfo.environment["BRIDGEVM_TEST_SECOND_VOLUME"]
            ?? ProcessInfo.processInfo.environment["BRIDGEVM_TEST_EXFAT_VOLUME"]
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let parent = volume.map { URL(fileURLWithPath: $0) } ?? root
        let folder = parent.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }
        let source = root.appendingPathComponent("report.txt"), output = folder.appendingPathComponent("report.txt")
        let event = UUID().uuidString, mark = "0083;12345678;BridgeVM;\(event)"
        try Data("report".utf8).write(to: source)
        XCTAssertEqual(mark.withCString { setxattr(source.path, "com.apple.quarantine", $0, mark.utf8.count, 0, 0) }, 0)
        try HvfDragOutOffer.place(source, at: output)
        XCTAssertEqual(try Data(contentsOf: output), Data("report".utf8))
        var bytes = [UInt8](repeating: 0, count: 256)
        let count = getxattr(output.path, "com.apple.quarantine", &bytes, bytes.count, 0, 0)
        // macOS can refresh the timestamp and agent on a cross-volume copy.
        let fields = String(decoding: bytes.prefix(max(0, count)), as: UTF8.self)
            .split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        XCTAssertEqual(fields.first, "0083")
        XCTAssertEqual(fields.last, event)
        try Data("other".utf8).write(to: source)
        XCTAssertThrowsError(try HvfDragOutOffer.place(source, at: output))
        XCTAssertEqual(try Data(contentsOf: output), Data("report".utf8))
        XCTAssertEqual(try Data(contentsOf: source), Data("other".utf8))
    }

    func testGreekFinalSigmaPromisesLandInReverseOrder() async throws {
        try await checkPromises("Οδηγός.txt", "ΟΔΗΓΌΣ.txt", secondName: "ΟΔΗΓΌΣ 2.txt")
    }

    func testMaximumLengthDuplicateKeepsWholeCharactersAndExtension() async throws {
        let prefix = String(repeating: "文", count: 248)
        let name = prefix + "e\u{301}x.txt" // 255 UTF-16 units; trimming two would split the accented e.
        try await checkPromises(name, name, secondName: prefix + " 2.txt")
    }

    private func checkPromises(_ first: String, _ second: String, secondName: String) async throws {
        let files = FileManager.default, root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let staged = root.appendingPathComponent("staged")
        for (slot, name) in [first, second].enumerated() {
            let folder = staged.appendingPathComponent("\(slot)")
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("\(slot)".utf8).write(to: folder.appendingPathComponent(name))
        }
        try "f 0/\(first)\nf 1/\(second)\n".write(to: staged.appendingPathComponent("items"), atomically: true, encoding: .utf8)
        let offer = try XCTUnwrap(HvfDragOutOffer(id: "duplicates", folder: staged))
        offer.finish(.success(()))
        for item in offer.items.reversed() {
            let promise = HvfDragOutPromise(offer: offer, item: item)
            let provider = NSFilePromiseProvider(fileType: item.type.identifier, delegate: promise)
            let name = promise.filePromiseProvider(provider, fileNameForType: provider.fileType)
            let landed = expectation(description: name)
            promise.filePromiseProvider(provider, writePromiseTo: root.appendingPathComponent(name)) { error in
                XCTAssertNil(error); landed.fulfill()
            }
            await fulfillment(of: [landed], timeout: 5)
        }
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(first), encoding: .utf8), "0")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(secondName), encoding: .utf8), "1")
    }

    /// The button went up and down again before Windows answered: the files stuck to a press that dragged nothing.
    func testALateAnswerNeverJoinsAnotherPress() throws {
        try HvfFramebufferAvailabilityFixture.run { _, session, view, _ in
            session.serviceStarted = true
            session.guestDragOut = true
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            defer { window.contentView = nil; window.close() }
            @MainActor func event(_ type: NSEvent.EventType, x: CGFloat) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 50), modifierFlags: [], timestamp: 0,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
            var drags = 0
            view.beginMacDrag = { _, _ in drags += 1 }
            view.mouseButtonHeld = { true }
            enum Press { case held, replaced, lostFocus }
            for press in [Press.held, .replaced, .lostFocus] {
                view.mouseDown(with: try event(.leftMouseDown, x: 50))
                view.dragOutIfOutside(try event(.leftMouseDragged, x: 300))
                let asked = try XCTUnwrap(session.dragOutAsked)
                if press == .lostFocus {
                    view.windowResignedKey() // releases the guest button before the physical mouse-up
                } else if press == .replaced {
                    view.mouseUp(with: try event(.leftMouseUp, x: 300))
                    view.mouseDown(with: try event(.leftMouseDown, x: 50))
                }
                try FileManager.default.createDirectory(at: asked.folder, withIntermediateDirectories: true)
                try "f 0/a.txt\n".write(to: asked.folder.appendingPathComponent("items"), atomically: true, encoding: .utf8)
                session.dragOutReported("BVAGENT DRAGOUT offered \(asked.id) items=1 files=1 bytes=1")
                XCTAssertEqual(drags, 1)
                XCTAssertEqual(FileManager.default.fileExists(atPath: asked.folder.path), press == .held)
                view.mouseUp(with: try event(.leftMouseUp, x: 50))
            }
        }
    }
}
