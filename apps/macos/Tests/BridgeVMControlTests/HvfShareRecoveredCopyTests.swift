import XCTest
import SwiftUI
@testable import BridgeVMControl

final class HvfShareRecoveredCopyTests: XCTestCase {
    @MainActor
    func testRecentFolderCopiesShowCompleteNamesAndDirectionsForThisBoot() {
        let destination = #"C:\BridgeVM Copies\Work (2)\문서.txt"#
        let events = BvAgentEvent.parse(lines: [
            "BVAGENT SHARE host->guest last boot bytes=23 t=10",
            "PSCI SYSTEM_RESET: reboot 1/3",
            "BVAGENT SHARE guest->host 문서.txt bytes=20 t=2",
            "BVAGENT SHARE host->guest \(destination) bytes=40 t=4",
            "BVAGENT SHARE host->guest hidden\u{202e} bytes=3 t=5",
            "BVAGENT SHARE put-error locked ERR PUT denied",
            "BVAGENT SHARE transfer-done host->guest \(destination) bytes=40 ms=5 mbps=0.3 t=6"
        ])
        XCTAssertEqual(HvfRecentFolderCopies.recent(in: events), [
            .init(name: destination, toWindows: true, bytes: 40),
            .init(name: "문서.txt", toWindows: false, bytes: 20)
        ])
    }

    @MainActor
    func testOnlyTheRightFolderCanClearAFailedCopy() {
        let notice = HvfShareRootNotice()
        let name = "analysis t=late bytes=tbd.txt"
        let first = #"C:\BridgeVM Copies\Work\\#(name)"#
        let second = #"C:\BridgeVM Copies\Work (2)\\#(name)"#
        let reports = BvAgentEvent.parse(lines: [
            "BVAGENT SHARE put-error \(first) ERR PUT locked",
            "BVAGENT SHARE host->guest \(second) bytes=40 t=11",
            "BVAGENT SHARE host->guest \(name) bytes=30 t=12",
            "BVAGENT SHARE host->guest \(first) bytes=20 t=13"
        ])
        for event in reports.dropLast() { notice.consume(event) }
        XCTAssertEqual(notice.putFailed?.last, first)
        XCTAssertEqual(reports.last, .shareEvent(kind: .hostToGuest, path: first, bytes: 20, tMs: 13))
        if let last = reports.last { notice.consume(last) }
        XCTAssertNil(notice.putFailed)
        XCTAssertEqual(BvAgentEvent.parse(lines: ["BVAGENT SHARE del guest->host \(name) t=14"]),
                       [.shareEvent(kind: .delete, path: name, bytes: nil, tMs: 14)])
    }

    @MainActor
    func testRecentCopiesStayVisibleThroughRetriesUntilRestart() throws {
        let notice = HvfShareRootNotice()
        var stream = BvAgentEvent.Stream()
        func report(_ name: String) -> String {
            "BVAGENT SHARE guest-copy " + Data(name.utf8).base64EncodedString()
        }
        @MainActor func feed(_ lines: [String]) {
            for event in stream.parse(lines) { notice.consume(event) }
        }
        @MainActor func height() throws -> CGFloat {
            let copy = try XCTUnwrap(notice.recoveredCopyNotice)
            let row = HvfNoticeRow(id: "share.recoveredCopy", symbol: "doc.on.doc", text: copy.text, help: copy.help)
            return NSHostingView(rootView: row.frame(width: 320)).fittingSize.height
        }
        let first = "Budget (Windows copy).xlsx", second = "회의 (Windows copy).txt"
        feed(["BVAGENT SHARE conflict kept-mac=Budget.xlsx windows-copy=\(first)", report(first)])
        XCTAssertEqual(notice.recoveredCopyNotice?.help, first)
        let single = try height()
        feed([report(second), report(second), "BVAGENT SHARE put-error 회의.txt ERR PUT denied"])
        XCTAssertNotNil(notice.putFailed)
        feed(["BVAGENT SHARE host->guest 회의.txt bytes=8 t=10"])
        XCTAssertNil(notice.putFailed)
        XCTAssertEqual(notice.recoveredCopyNotice?.help, second + "\n" + first)
        XCTAssertGreaterThan(try height(), single)
        feed(["BVAGENT SHARE skip video.mov too-large 18000000000", report("Third.txt")])
        // After moving a copy aside, a later conflict can reuse its leaf name.
        feed([report(first)])
        XCTAssertFalse(notice.recoveredCopyNotice?.text.contains("older") == true)
        feed([report("Fourth.txt")])
        XCTAssertTrue(notice.displayed?.text.contains("video.mov") == true)
        XCTAssertEqual(notice.recoveredCopyNotice?.help, "Fourth.txt\n" + first + "\nThird.txt")
        XCTAssertTrue(notice.recoveredCopyNotice?.text.contains("older") == true)
        feed(["PSCI SYSTEM_RESET: reboot 1/3"])
        XCTAssertNil(notice.recoveredCopyNotice)
        feed([report(first)])
        XCTAssertEqual(notice.recoveredCopyNotice?.text, "Both versions were kept. The Windows copy is named:")
    }

    @MainActor
    func testWindowsKeptACopyDuringUploadBeforeTheMacHasIt() {
        let notice = HvfShareRootNotice()
        var stream = BvAgentEvent.Stream()
        let copy = "이전 (Windows copy 2).txt"
        func report(_ leaf: String) -> String {
            "BVAGENT SHARE guest-copy " + Data(leaf.utf8).base64EncodedString()
        }
        for event in stream.parse(["BVAGENT SHARE guest->host \(copy) bytes=8 t=10", report("folder/file.txt"),
                                   report("C:\\other"), report("hidden\nname"), report("..")]) {
            notice.consume(event)
        }
        XCTAssertNil(notice.lastRecoveredCopy)
        for event in stream.parse([report(copy), "BVAGENT SHARE host->guest 이전.txt bytes=10 t=20"]) {
            notice.consume(event)
        }
        XCTAssertEqual(notice.lastRecoveredCopy, copy)
        let a = #"C:\BridgeVM Copies\계획"#
        let b = a + " (2)"
        for dir in [a, b] {
            for event in stream.parse([report(copy) + " root=" + dir]) { notice.consume(event) }
        }
        XCTAssertEqual(notice.recoveredCopyNotice?.help, "\(copy)  ·  \(b)\n\(copy)  ·  \(a)\n\(copy)")
    }

    @MainActor
    func testShortenedCopyNameCanLoseAFieldSeparatorFromTheOriginal() {
        let notice = HvfShareRootNotice()
        let stem = String(repeating: "가", count: 76)
        let original = stem + " windows-copy=Q3.xlsx"
        // host_destination.rs cuts the stem to 235 UTF-8 bytes for the label and extension.
        let copy = stem + " window (Windows copy).xlsx"
        XCTAssertEqual(copy.utf8.count, 255)
        var stream = BvAgentEvent.Stream()
        for event in stream.parse(["BVAGENT SHARE conflict kept-mac=\(original) windows-copy=\(copy)"]) {
            notice.consume(event)
        }
        XCTAssertEqual(notice.lastRecoveredCopy, copy)
    }

    @MainActor
    func testRecoveredSiblingKeepsItsExactNameAlongsideExistingWarningUntilReset() {
        let notice = HvfShareRootNotice()
        var stream = BvAgentEvent.Stream()
        let name = "회의 windows-copy=Q3 예산.최종.xlsx"
        let copy = "회의 windows-copy=Q3 예산.최종 (Windows copy 2).xlsx"
        let marker = "BVAGENT SHARE conflict kept-mac=\(name) windows-copy=\(copy)"

        for event in stream.parse(["BVAGENT SHARE root-state blocked", marker + "\r"]) {
            notice.consume(event)
        }
        XCTAssertEqual(notice.lastRecoveredCopy, copy)
        XCTAssertTrue(notice.isBlocked)
        XCTAssertNotNil(notice.displayed)

        notice.reset()
        XCTAssertNil(notice.lastRecoveredCopy)
        for event in stream.parse(["BVAGENT CMD sample exit=0", marker, "BVAGENT END sample",
                                   "BVAGENT SHARE conflict kept-mac=doc.txt windows-copy=../../other.txt"]) {
            notice.consume(event)
        }
        XCTAssertNil(notice.lastRecoveredCopy)
    }
}
