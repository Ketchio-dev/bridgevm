import Foundation
import XCTest
@testable import BridgeVMControl

final class HvfOrderedInputQueueTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000)

    private func receipt(_ command: String, count: Int) -> [String] {
        let id = command.split(separator: " ")[1]
        return ["BVAGENT CMD \(command) exit=0", "BVINPUT_INSERTED \(id) \(count)", "BVAGENT END \(command)"]
    }

    func testTextThenEnterIsSentOnlyAfterExactTextReceipt() {
        var stream = HvfOrderedInputQueue()
        XCTAssertTrue(stream.enqueue(.text("\u{D55C}"), now: now))
        XCTAssertTrue(stream.enqueue(.key("enter"), now: now))
        var sent: [String] = []
        let first = stream.advance(lines: [], now: now) { sent.append($0); return true }
        guard case let .sent(id) = first else { return XCTFail("first request not sent") }
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(sent[0].hasPrefix("TEXTINPUT "))
        XCTAssertEqual(stream.advance(lines: [], now: now) { _ in XCTFail("duplicate send"); return true }, .waiting)
        XCTAssertEqual(stream.advance(lines: receipt(sent[0], count: 2), now: now) {
            _ in XCTFail("next request sent inside receipt batch"); return true
        }, .inserted(id))
        guard case .sent = stream.advance(lines: [], now: now, send: { sent.append($0); return true }) else {
            return XCTFail("key request not sent")
        }
        XCTAssertTrue(sent[1].hasPrefix("KEYINPUT "))
        XCTAssertEqual(stream.count, 1)
    }

    func testPartialInsertionCancelsAllWithoutReplay() {
        var stream = HvfOrderedInputQueue()
        XCTAssertTrue(stream.enqueue(.key("ctrl+v"), now: now))
        XCTAssertTrue(stream.enqueue(.text("next"), now: now))
        var command = ""
        _ = stream.advance(lines: [], now: now) { command = $0; return true }
        XCTAssertEqual(stream.advance(lines: receipt(command, count: 1), now: now) { _ in false },
                       .cancelled(.transportFailed, discarded: 2))
        XCTAssertEqual(stream.count, 0)
        XCTAssertEqual(stream.advance(lines: receipt(command, count: 4), now: now) {
            _ in XCTFail("replayed failed batch"); return true
        }, .idle)
    }

    func testTransportFailureAndExpiryCancelQueuedEvents() {
        var stream = HvfOrderedInputQueue()
        XCTAssertTrue(stream.enqueue(.text("a"), now: now))
        XCTAssertEqual(stream.advance(lines: [], now: now) { _ in false },
                       .cancelled(.transportFailed, discarded: 1))
        XCTAssertTrue(stream.enqueue(.text("b"), now: now))
        XCTAssertEqual(stream.advance(lines: [], now: now.addingTimeInterval(30)) {
            _ in XCTFail("expired event sent"); return true
        }, .cancelled(.expired, discarded: 1))
    }

    func testTargetChangeAndOldReceiptDoNotCompleteNewRequest() {
        var stream = HvfOrderedInputQueue()
        XCTAssertTrue(stream.enqueue(.text("old"), now: now))
        var old = ""
        _ = stream.advance(lines: [], now: now) { old = $0; return true }
        XCTAssertEqual(stream.cancel(.targetChanged), .cancelled(.targetChanged, discarded: 1))
        XCTAssertTrue(stream.enqueue(.text("new"), now: now))
        var fresh = ""
        _ = stream.advance(lines: receipt(old, count: 6), now: now) { fresh = $0; return true }
        XCTAssertNotEqual(old, fresh)
        XCTAssertEqual(stream.advance(lines: receipt(old, count: 6), now: now) { _ in false }, .waiting)
    }

    func testInvalidKeysAreRejectedBeforeQueueAdmission() {
        var stream = HvfOrderedInputQueue()
        XCTAssertFalse(stream.enqueue(.key("ctrl+alt+delete"), now: now))
        XCTAssertFalse(stream.enqueue(.text(""), now: now))
        XCTAssertEqual(stream.count, 0)
    }

    func testQueuedAndActiveTimeoutsNeverReplayUnknownInput() throws {
        var queue = HvfOrderedInputQueue()
        XCTAssertTrue(queue.enqueue(.text("queued"), now: now))
        XCTAssertEqual(queue.advance(lines: [], now: now.addingTimeInterval(30)) { _ in true }, .cancelled(.expired, discarded: 1))
        XCTAssertTrue(queue.enqueue(.text("active"), now: now))
        let active = try queue.take(now: now)
        XCTAssertTrue(queue.enqueue(.key("enter"), now: now))
        XCTAssertEqual(queue.advance(lines: HvfOrderedInputQueue.receipt(active), now: now.addingTimeInterval(30)) { _ in true },
                       .cancelled(.expired, discarded: 2))
        XCTAssertEqual(queue.advance(lines: [], now: now.addingTimeInterval(31)) { _ in true }, .idle)
        XCTAssertTrue(queue.enqueue(.text("waiting"), now: now))
        _ = try queue.take(now: now)
        XCTAssertEqual(queue.advance(lines: [], now: now.addingTimeInterval(30)) { _ in true }, .cancelled(.expired, discarded: 1))
    }

    func testCountAndUTF8ByteLimitsIncludeActiveInputAndRejectWithoutEviction() throws {
        var queue = HvfOrderedInputQueue()
        XCTAssertFalse(queue.enqueue(.text(""), now: now))
        let full = String(repeating: "\u{d55c}", count: 21_845) + "x"
        XCTAssertTrue(queue.enqueue(.text(full), now: now))
        let active = try queue.take(now: now)
        XCTAssertEqual(queue.byteCount, HvfOrderedInputQueue.maximumBytes)
        XCTAssertFalse(queue.enqueue(.key("tab"), now: now))
        XCTAssertTrue(queue.confirm(active, now: now))
        for _ in 0..<HvfOrderedInputQueue.maximumEvents {
            XCTAssertTrue(queue.enqueue(.key("tab"), now: now))
        }
        _ = try queue.take(now: now)
        XCTAssertFalse(queue.enqueue(.key("tab"), now: now))
        XCTAssertEqual(queue.count, HvfOrderedInputQueue.maximumEvents)
    }

    /// Typing faster than Windows takes each text (148 synthetic characters in 0.4 s, seen live, or any typing while
    /// Windows stalls) filled the 64 slots one per key and refused the rest. Behind the awaited text, typed text joins
    /// the typed text before it, in order; a key between them, or a draft's text, stays its own event.
    func testTypedTextJoinsTheUnsentTextBeforeItBehindAnAwaitedReceipt() throws {
        var queue = HvfOrderedInputQueue()
        XCTAssertTrue(queue.enqueue(.text("a"), now: now))
        let first = try queue.take(now: now)
        let typed = (0..<148).map { String(UnicodeScalar(UInt8(97 + $0 % 26))) }
        for character in typed { XCTAssertTrue(queue.enqueue(.text(character), now: now), "\(character) refused") }
        XCTAssertTrue(queue.enqueue(.key("enter"), now: now))
        XCTAssertTrue(queue.enqueue(.text("한"), now: now))
        XCTAssertTrue(queue.enqueue(.text("글"), now: now))
        let draft = HvfTextDraftDelivery(multiline: false, onSent: nil)
        XCTAssertTrue(queue.enqueue(.text("draft", draft: draft), now: now))
        XCTAssertEqual(queue.count, 5, "the awaited text, the typed text, enter, 한글, the draft")

        XCTAssertTrue(queue.confirm(first, now: now))
        var sent: [HvfOrderedInputQueue.Event] = []
        while queue.count > 0 {
            let next = try queue.take(now: now)
            sent.append(next.event)
            XCTAssertTrue(queue.confirm(next, now: now))
        }
        XCTAssertEqual(sent, [.text(typed.joined()), .key("enter"), .text("한글"), .text("draft", draft: draft)])
        XCTAssertEqual(queue.byteCount, 0)
    }
}

/// What the agent does with the queue's requests.
extension HvfOrderedInputQueue {
    typealias Sent = (event: Event, command: String)

    /// Sends the next request.
    mutating func take(now: Date) throws -> Sent {
        var command: String?
        let update = advance(lines: [], now: now) { command = $0; return true }
        guard case .sent = update, let event = events.first else { throw UnexpectedUpdate(update: update) }
        return (event, try XCTUnwrap(command))
    }

    /// Windows inserted all of it.
    mutating func confirm(_ sent: Sent, now: Date) -> Bool {
        if case .inserted = advance(lines: Self.receipt(sent), now: now, send: { _ in false }) { return true }
        return false
    }

    static func receipt(_ sent: Sent) -> [String] {
        let words = sent.command.split(separator: " "), label = words.prefix(2).joined(separator: " ")
        return ["BVAGENT CMD \(label) exit=0", "BVINPUT_INSERTED \(words[1]) \(HvfGuestInputEncoding(sent.event)?.insertedEventCount ?? 0)",
                "BVAGENT END \(label)"]
    }

    private struct UnexpectedUpdate: Error { let update: Update }
}
