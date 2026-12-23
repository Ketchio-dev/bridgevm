import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfInputCancellationDiagnosticTests: XCTestCase {
    private let binding = ["disk", "vars", "evidence", "control"]

    func testFailedSendAfterReceiptReportsOnlyRemainingCancelledEntries() throws {
        try withDriver { driver, diagnostics in
            for event in [HvfOrderedInputQueue.Event.text("a"), .text("private fixture"), .key("enter")] {
                XCTAssertEqual(driver.route(event, binding: binding), .queued)
            }
            var first = ""
            driver.poll(binding: binding, serviceReady: true, lines: []) { first = $0; return true }
            let generation = driver.textInputGeneration
            var attempted = 0
            driver.poll(binding: binding, serviceReady: true, lines: receipt(first)) { _ in attempted += 1; return false }
            XCTAssertEqual(attempted, 1)
            XCTAssertEqual(driver.router.count, 0)
            XCTAssertEqual(driver.router.failure, .requestFailed)
            XCTAssertNotEqual(driver.textInputGeneration, generation)
            XCTAssertEqual(diagnostics(), ["ordered input cancelled: transportFailed, discarded=2"])
            driver.poll(binding: binding, serviceReady: true, lines: receipt(first)) { _ in
                XCTFail("Cancelled input must not be replayed"); return true
            }
            XCTAssertEqual(diagnostics().count, 1)
        }
    }

    /// A request Windows never confirmed leaves basic keyboard and mouse (input.ctl) until the agent restarts; the
    /// session is told both ways, so the display can say so.
    func testStoppedInputIsReportedAndClearsWhenTheAgentRestarts() throws {
        try withDriver { driver, _ in
            var reports: [Bool] = []
            driver.onInputStoppedChange = { reports.append($0) }
            XCTAssertEqual(driver.route(.text("a"), binding: binding), .queued)
            XCTAssertEqual(driver.route(.key("enter"), binding: binding), .queued)
            var first = ""
            driver.poll(binding: binding, serviceReady: true, lines: []) { first = $0; return true }
            driver.poll(binding: binding, serviceReady: true, lines: receipt(first)) { _ in false }
            XCTAssertEqual(driver.router.failure, .requestFailed)
            XCTAssertEqual(driver.route(.key("a"), binding: binding), .legacy)
            XCTAssertEqual(reports, [true], "reported once")
            driver.poll(binding: binding, serviceReady: true, lines: ["BVAGENT SERVICE start"]) { _ in true }
            XCTAssertNil(driver.router.failure)
            XCTAssertEqual(reports, [true, false])
        }
    }

    /// The session processes the whole log batch before polling input. The next boot's service can already be
    /// accepting commands, but a window handle from the previous Windows desktop no longer identifies that window.
    func testDeferredFocusDoesNotCrossAWindowsRestartOrBindingChange() throws {
        for next in [binding, ["other"]] {
            try withDriver { driver, _ in
                var sent: [String] = []
                func send(_ line: String) -> Bool { sent.append(line); return true }
                XCTAssertEqual(driver.route(.text("a"), binding: binding), .queued)
                driver.poll(binding: binding, serviceReady: true, lines: [], send: send)
                let text = try XCTUnwrap(sent.last)
                driver.sendAfterInput("WINFOCUS 43", send: send)

                let boot = [HvfGuestResetRecord.processRecreation, "BVAGENT SERVICE start t=2"]
                let lines = next == binding ? receipt(text) + boot : []
                driver.poll(binding: next, serviceReady: true, lines: lines, send: send)
                driver.poll(binding: next, serviceReady: true, lines: [], send: send)
                let verbs = sent.dropFirst().map { $0.prefix(while: { $0 != " " }) }
                XCTAssertEqual(verbs, next == binding ? ["INPUTCAPS"] : [], "no old window command to the new service")
            }
        }
    }

    /// Pause cancels the text without polling the session inside its write. A Mac window that becomes key
    /// before the next poll must not lose focus to the older request.
    func testNewFocusSupersedesFocusBehindInputCancelledForPause() throws {
        try withDriver { driver, _ in
            var sent: [String] = []
            func send(_ line: String) -> Bool { sent.append(line); return true }
            XCTAssertEqual(driver.route(.text("a"), binding: binding), .queued)
            driver.poll(binding: binding, serviceReady: true, lines: [], send: send)
            driver.sendAfterInput("WINFOCUS 43", send: send)
            driver.cancelTarget(beforePause: send)
            XCTAssertEqual(sent.count, 1, "no window verb inside the Pause write")
            driver.sendAfterInput("WINFOCUS 44", replaces: { $0.hasPrefix("WINFOCUS ") }, send: send)
            // If the Pause write failed, fresh input can trigger that next poll itself.
            XCTAssertEqual(driver.route(.text("b"), binding: binding), .queued)
            driver.poll(binding: binding, serviceReady: true, lines: [], send: send)
            let fresh = try XCTUnwrap(sent.last)
            XCTAssertTrue(fresh.hasPrefix("TEXTINPUT ") && fresh.hasSuffix(Data("b".utf8).base64EncodedString()))
            driver.poll(binding: binding, serviceReady: true, lines: receipt(fresh), send: send)
            XCTAssertEqual(Array(sent.dropFirst()), ["WINFOCUS 44", fresh])
        }
    }

    /// One cancelled text request can leave more than one release. Neither a Pause nor a rejected request
    /// should move focus between those releases, lose the window command or replay the text.
    func testDeferredFocusWaitsForBothHeldKeysAfterPauseOrRejection() throws {
        for pause in [true, false] {
            try withDriver { driver, _ in
                var sent: [String] = []
                func send(_ line: String) -> Bool { sent.append(line); return true }
                @MainActor func poll(_ lines: [String] = []) {
                    driver.poll(binding: binding, serviceReady: true, lines: lines, send: send)
                }
                driver.onLegacyReplay = { _ in XCTFail("unexpected replay") }
                for key in ["left", "right"] {
                    XCTAssertEqual(driver.route(.key("down:" + key), binding: binding), .queued)
                    poll()
                    poll(receipt(try XCTUnwrap(sent.last), count: 1))
                }
                XCTAssertEqual(driver.route(.text("a"), binding: binding), .queued)
                poll()
                let text = try XCTUnwrap(sent.last)
                driver.sendAfterInput("WINFOCUS 43", send: send)
                if pause {
                    driver.cancelTarget(beforePause: send)
                } else {
                    let label = text.split(separator: " ").prefix(2).joined(separator: " ")
                    poll(["BVAGENT CMD \(label) exit=1", "BVAGENT END \(label)"])
                    XCTAssertEqual(driver.router.failure, .requestFailed)
                    poll()
                }
                for key in ["left", "right"] {
                    let release = try XCTUnwrap(sent.last)
                    XCTAssertTrue(release.hasPrefix("KEYINPUT "))
                    XCTAssertTrue(release.hasSuffix(Data("up:\(key)".utf8).base64EncodedString()))
                    XCTAssertFalse(sent.contains("WINFOCUS 43"), "focus before up:\(key) receipt, pause=\(pause)")
                    poll(receipt(release, count: 1))
                }
                XCTAssertEqual(sent.last, "WINFOCUS 43")
                XCTAssertEqual(sent.count, 6, "two presses, one text, two releases and one focus")
            }
        }
    }

    func testTargetChangeReportsCancelledEntriesOnceAndAdmitsFreshInput() throws {
        for sent in [false, true] {
            try withDriver { driver, diagnostics in
                XCTAssertEqual(driver.route(.text("old target"), binding: binding), .queued)
                XCTAssertEqual(driver.route(.key("enter"), binding: binding), .queued)
                if sent { driver.poll(binding: binding, serviceReady: true, lines: []) { _ in true } }
                driver.cancelTarget()
                XCTAssertEqual(driver.router.count, 0)
                XCTAssertEqual(driver.router.state, .ready)
                XCTAssertEqual(diagnostics(), ["ordered input cancelled: targetChanged, discarded=2"])
                driver.cancelTarget()
                XCTAssertEqual(diagnostics().count, 1, "An empty cancellation is silent")
                XCTAssertEqual(driver.route(.text("new target"), binding: binding), .queued)
            }
        }
    }

    func testSuccessfulContinuationAndEmptyTargetChangeDoNotReportCancellation() throws {
        try withDriver { driver, diagnostics in
            driver.cancelTarget()
            XCTAssertEqual(diagnostics(), [])
            XCTAssertEqual(driver.route(.text("a"), binding: binding), .queued)
            XCTAssertEqual(driver.route(.key("enter"), binding: binding), .queued)
            var first = "", second = ""
            driver.poll(binding: binding, serviceReady: true, lines: []) { first = $0; return true }
            driver.poll(binding: binding, serviceReady: true, lines: receipt(first)) { second = $0; return true }
            XCTAssertTrue(second.hasPrefix("KEYINPUT "))
            XCTAssertEqual(driver.router.count, 1)
            XCTAssertEqual(diagnostics(), [])
            driver.poll(binding: binding, serviceReady: true, lines: receipt(second)) { _ in
                XCTFail("No remaining request should be sent"); return false
            }
            XCTAssertEqual(driver.router.count, 0)
            XCTAssertEqual(diagnostics(), [])
        }
    }

    private func receipt(_ command: String, count: Int = 2) -> [String] {
        let fields = command.split(separator: " ")
        let label = fields.prefix(2).joined(separator: " ")
        return ["BVAGENT CMD \(label) exit=0", "BVINPUT_INSERTED \(fields[1]) \(count)", "BVAGENT END \(label)"]
    }

    private func withDriver(_ body: (HvfSessionInputDriver, () -> [String]) throws -> Void) throws {
        let driver = HvfSessionInputDriver()
        driver.beginOwnedBoot(binding: binding)
        defer { driver.beginOwnedBoot(binding: binding) }
        var command = ""
        driver.poll(binding: binding, serviceReady: true, lines: []) { command = $0; return true }
        let id = try XCTUnwrap(command.split(separator: " ").last)
        driver.poll(binding: binding, serviceReady: true, lines: ["BVAGENT CMD \(command) exit=0",
            "BVINPUT_CAPS \(id) 3 TEXTINPUT KEYINPUT POINTERINPUT 65536", "BVINPUT_KEYS \(id) HOLD",
            "BVAGENT END \(command)"]) { _ in false }
        driver.poll(binding: binding, serviceReady: true, lines: []) { _ in false }
        XCTAssertEqual(driver.router.state, .ready)
        var diagnostics: [String] = []
        driver.onDiagnostic = { diagnostics.append($0) }
        try body(driver, { diagnostics })
    }
}
