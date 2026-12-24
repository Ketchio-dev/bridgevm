import Foundation
import XCTest
@testable import BridgeVMControl

final class HvfOwnedRuntimeLedgerTests: XCTestCase {
    func ledger() throws -> HvfOwnedRuntimeLedger {
        let event = try HvfOwnedRuntimeCodecTests.event("ready")
        return HvfOwnedRuntimeLedger(identity: .init(token: try XCTUnwrap(UUID(uuidString: event.runToken)),
            processID: event.runnerPID), manifestSHA256: try XCTUnwrap(event.ready).manifestSHA256)
    }
    func event(_ name: String, changing: (inout [String: Any]) -> Void) throws -> HvfOwnedRuntimeEvent {
        var value = try XCTUnwrap(JSONSerialization.jsonObject(with: HvfOwnedRuntimeCodecTests.data(name)) as? [String: Any])
        changing(&value)
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
        return try JSONDecoder().decode(HvfOwnedRuntimeEvent.self, from: data)
    }

    private let run = ["ready", "swtpm-started", "helper-started", "stop-ack", "helper-reaped", "swtpm-reaped"]

    func testCompleteAnswersThisStopAndEndsTheRun() throws {
        var ledger = try ledger()
        for name in run { try ledger.accept(HvfOwnedRuntimeCodecTests.event(name)) }
        let complete = try HvfOwnedRuntimeCodecTests.event("complete")
        ledger.stopOperationID = UUID()
        XCTAssertThrowsError(try ledger.accept(complete), "another stop's receipt")
        ledger.stopOperationID = UUID(uuidString: try XCTUnwrap(complete.complete?.operationID))
        try ledger.accept(complete)
        XCTAssertNotNil(ledger.complete)
        XCTAssertThrowsError(try ledger.accept(event("complete") { $0["sequence"] = 8 }))
    }

    func testAnotherRunsEventsAreRefusedAndDoNotAdvanceTheLedger() throws {
        var ledger = try ledger()
        for (key, value) in [("runnerPID", 99), ("runToken", UUID().uuidString.lowercased()), ("sequence", 2),
                             ("ready", ["manifestSHA256": String(repeating: "b", count: 64)])] as [(String, Any)] {
            XCTAssertThrowsError(try ledger.accept(event("ready") { $0[key] = value }), key)
        }
        try ledger.accept(HvfOwnedRuntimeCodecTests.event("ready"))
        XCTAssertTrue(ledger.ready)
        try ledger.accept(event("ready") { $0["sequence"] = 2; $0["kind"] = "addedLater" })
    }

    func testACompleteCannotHideARunningChild() throws {
        for reaped in ["helper-reaped", "swtpm-reaped"] {
            var ledger = try ledger()
            for name in run.prefix(4) { try ledger.accept(HvfOwnedRuntimeCodecTests.event(name)) }
            try ledger.accept(event(reaped) { $0["sequence"] = 5 })
            XCTAssertThrowsError(try ledger.accept(event("complete-not-admitted") { $0["sequence"] = 6 }))
            XCTAssertNil(ledger.complete)
        }
    }
}
