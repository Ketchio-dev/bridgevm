import ApplicationServices
import XCTest
@testable import BridgeVMProductE2E

final class T17AXTests: XCTestCase {
    private struct Node: Hashable { let name: String; var id: String?; var role = "AXButton"; var unreadable = false }
    private static let changing = T17Blocker(code: "ui-element-missing", detail: "AXChildren read failed", transient: true)

    private func find(_ id: String, _ roles: Set<String>? = ["AXButton"], _ nodes: Node...) throws -> Node? {
        try T17AX.find(id, roles: roles, in: nodes) { node, name in
            if name == kAXRoleAttribute { return node.role }
            if node.unreadable { throw Self.changing }
            return node.id
        }
    }

    func testFindNeedsTheIdentifierAndRoleOnceAndNeverReportsAnUnreadableTreeAsAbsence() throws {
        let start = Node(name: "start", id: "start"), other = Node(name: "other", id: "start", role: "AXGroup")
        let broken = Node(name: "broken", unreadable: true), text = Node(name: "text", role: "AXTextArea", unreadable: true)
        XCTAssertEqual(try find("start", ["AXButton"], other, broken, start), start)
        XCTAssertNil(try find("start", ["AXButton"], other, text), "the preview text area's identifier is never read")
        XCTAssertThrowsError(try find("start", ["AXButton"], other, broken))
        XCTAssertThrowsError(try find("start", ["AXButton"], start, Node(name: "second", id: "start"))) {
            XCTAssertEqual(($0 as? T17Blocker)?.transient, false)
        }
        let state = Node(name: "state", id: "bridgevm.windows.runtime.state.stopped")
        XCTAssertEqual(try find("bridgevm.windows.runtime.state", nil, state), state)
        XCTAssertEqual(T17CodedIdentifier.code(state.id), "stopped")
    }

    func testWalkVisitsACycleOnceAndIsBounded() throws {
        XCTAssertEqual(try T17AX.walk(1) { [$0 % 3 + 1, 1] }, [1, 2, 3])
        XCTAssertThrowsError(try T17AX.walk(0, limit: 10) { [$0 + 1] })
    }

    func testPollReadsAChangingTreeAgainAndReportsItAtTheDeadline() throws {
        var clock = 0.0, reads = 0
        func poll(_ timeout: TimeInterval, _ read: () throws -> Int?) throws -> Int {
            try T17AXPoll.until(timeout: timeout, now: { clock }, pause: { clock += 0.5 },
                                missing: { T17Blocker(code: "gone", detail: "gone") }) { reads += 1; return try read() }
        }
        XCTAssertEqual(try poll(0) { if reads < 3 { throw Self.changing }; return 7 }, 7)
        reads = 0
        XCTAssertThrowsError(try poll(1) { nil }) { XCTAssertEqual(($0 as? T17Blocker)?.detail, "gone") }
        XCTAssertEqual(reads, 3)
        XCTAssertThrowsError(try poll(1) { throw Self.changing }) {
            XCTAssertEqual(($0 as? T17Blocker)?.detail, "gone; AXChildren read failed")
        }
        reads = 0
        XCTAssertThrowsError(try poll(1) { throw T17Blocker(code: "refused", detail: "") })
        XCTAssertEqual(reads, 1, "only a changing tree is read again")
    }

    func testAVisibleCreationErrorStopsTheWaitWithItsCodeButNotItsText() {
        func check(_ id: String) throws {
            try T17CreationFailure.check([Node(name: "error", id: id)]) { node, _ in node.id }
        }
        XCTAssertNoThrow(try check("bridgevm.windows.install.view"))
        for (id, reason) in [("bridgevm.create.error.invalid-vm-name", "invalid-vm-name"),
                             ("bridgevm.create.error./private/secret", "creation-error-unclassified")] {
            XCTAssertThrowsError(try check(id)) {
                XCTAssertEqual($0 as? T17Blocker, T17Blocker(code: "vm-creation-failed", detail: "stage=create;reason=\(reason)"))
            }
        }
    }

    func testPressWaitsForTheControlAndRepeatsOnlyCannotComplete() throws {
        func press(_ answers: [AXError], enabledAfter: Int = 0, activates: Bool = true) -> (presses: Int, passed: Bool) {
            var clock = Date(timeIntervalSince1970: 0), presses = 0, reads = 0
            let passed = (try? T17PressAction.perform(identifier: "start", timeout: 1, enabled: { reads += 1; return reads > enabledAfter },
                press: { presses += 1; return answers[min(presses, answers.count) - 1] }, activate: { activates },
                now: { clock }, pause: { clock += 0.25 })) != nil
            return (presses, passed)
        }
        XCTAssertTrue(press([.success]) == (1, true))
        XCTAssertTrue(press([.success], enabledAfter: 2) == (1, true))
        XCTAssertTrue(press([.success], enabledAfter: 9) == (0, false))
        XCTAssertTrue(press([.cannotComplete, .success]) == (2, true))
        XCTAssertTrue(press([.cannotComplete], activates: false) == (1, false))
        XCTAssertTrue(press([.invalidUIElement]) == (1, false))
    }
}
