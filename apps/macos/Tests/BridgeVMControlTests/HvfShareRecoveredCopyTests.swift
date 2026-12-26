import XCTest
@testable import BridgeVMControl

final class HvfShareRecoveredCopyTests: XCTestCase {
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
