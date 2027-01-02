import Foundation
import XCTest
@testable import BridgeVMControl

final class NativeCLIStartTests: XCTestCase {
    private typealias Fixture = NativeRuntimeControlTestSupport

    func testStartOptionsAndAbsentOwnerNeverCreateLibrary() throws {
        XCTAssertEqual(try NativeCLIOptions.parse(arguments: ["start", "개발-vm", "--json"]).command, .start("개발-vm"))
        XCTAssertTrue(try NativeCLIOptions.parse(arguments: ["start", "--help"]).showHelp)
        for args in [["start"], ["start", "../vm"], ["start", "vm", "extra"], ["start", "vm", "--timeout", "0"]] {
            XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: args))
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("start-absent-\(UUID().uuidString)")
        let result = NativeCLIRuntimeStart.run(rootURL: root, id: "vm")
        XCTAssertFalse(result.started)
        XCTAssertEqual(result.unavailableReason, "ownerUnavailable")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    /// Asks again until the VM has started, through answers the app was too busy to give.
    func testTheWaitEndsOnlyWithAStartAFailureARefusalOrTheDeadline() {
        typealias Reply = NativeRuntimeReply<Int>
        func wait(_ answers: [() throws -> Reply]) -> (Int?, String?, Int) {
            var time = 0.0, asked = 0
            let (value, failure) = NativeCLIWaiter.wait(seconds: 30, now: { time }, pause: { time += 10 }, query: {
                defer { asked += 1 }
                return try answers[min(asked, answers.count - 1)]()
            }, ended: { $0 == 0 ? nil : $0 > 0 ? .success(()) : .failure(.init(reason: "x")) })
            return (value, failure, asked)
        }
        let pending = { Reply(observation: 0) }, busy: () throws -> Reply = { throw NativeRuntimeError.timedOut }
        XCTAssertTrue(wait([pending, busy, { .init(observation: 5) }]) == (5, nil, 3))
        XCTAssertTrue(wait([pending, { .init(observation: -1) }]) == (-1, "x", 2))
        XCTAssertTrue(wait([pending, { .init(reason: "This VM is moving.") }]) == (0, "This VM is moving.", 2))
        XCTAssertTrue(wait([pending, { throw NativeRuntimeError.ownerUnavailable }]) == (0, "ownerUnavailable", 2))
        XCTAssertTrue(wait([pending]) == (0, "deadlineExceeded", 3))
    }

    /// The most common failure, BridgeVM not open, printed only the code `ownerUnavailable`.
    func testCommonFailureCodesPrintASentenceAndJSONKeepsTheCode() throws {
        let output = NativeCLIRuntimeStart(vmID: "vm", libraryPath: "/l", appInstanceID: nil, operationID: "op",
            started: false, observation: nil, unavailableReason: "ownerUnavailable")
        XCTAssertTrue(output.text.contains(
            "\nBridgeVM isn’t open for this library. Open BridgeVM, then try again."), output.text)
        XCTAssertTrue(String(decoding: try JSONEncoder().encode(output), as: UTF8.self).contains("ownerUnavailable"))
        XCTAssertEqual(NativeCLIReason.sentence("deadlineExceeded", vmID: "vm", action: "starting"),
                       "BridgeVM is still starting the VM. Run `bridgevm app status vm` to follow it.")
    }

    /// The transport, the app and the waiter report codes; text prints a sentence for every one,
    /// including a code added later. App sentences pass through unchanged.
    func testEveryFailureCodePrintsASentence() {
        for code in ["transportFailure", "invalidEndpoint", "peerRejected", "invalidMessage",
                     "startupFailed", "refused", "aCodeAddedLater"] {
            let text = NativeCLIReason.sentence(code, vmID: "vm", action: "starting")
            XCTAssertFalse(text.contains(code), text)
            XCTAssertTrue(text.hasPrefix("BridgeVM ") && text.hasSuffix("."), text)
        }
        XCTAssertEqual(NativeCLIReason.sentence("transportFailure", vmID: "vm", action: "starting"),
                       "BridgeVM didn’t answer correctly. Quit and reopen BridgeVM, then try again.")
        XCTAssertEqual(NativeCLIReason.sentence("aCodeAddedLater", vmID: "vm", action: "starting"),
                       "BridgeVM couldn’t finish this request. Check the VM in BridgeVM, then try again.")
        XCTAssertEqual(NativeCLIReason.sentence("This VM is already running.", vmID: "vm", action: "starting"),
                       "This VM is already running.")
    }

    func testAReplacedStartIsCheckedInTheSelectedLibrary() {
        let result = NativeCLIRuntimeStart(vmID: "vm", libraryPath: "/Volumes/Dev Lab/VMs", appInstanceID: nil, operationID: "op",
            started: false, observation: nil, unavailableReason: NativeRuntimeAppHandlers.startReplaced)
        XCTAssertEqual(result.text, "Couldn’t confirm that vm started.\nBridgeVM was reopened or got another start of this VM. "
            + "Check `bridgevm app status vm --library '/Volumes/Dev Lab/VMs'`, then try again.\n")
    }

    /// Text names the result in plain words; the run token, PIDs, operation and scope stay in JSON.
    func testStartTextIsPlainAndJSONKeepsTheRunIdentity() throws {
        let target = NativeRuntimeProcessObservation(token: Fixture.token, processID: 123)
        let started = NativeCLIRuntimeStart(vmID: "vm", libraryPath: "/l", appInstanceID: Fixture.app,
            operationID: Fixture.operationID, started: true,
            observation: .init(phase: .started, target: target, helperPID: 456), unavailableReason: nil)
        XCTAssertEqual(started.text, "Started vm. The guest OS may still be starting up.\n")
        let json = String(decoding: try JSONEncoder().encode(started), as: UTF8.self)
        for value in [Fixture.token, Fixture.operationID, "app-owned-runtime-start", "\"started\"", "456"] {
            XCTAssertTrue(json.contains(value), value)
        }
        let pending = NativeCLIRuntimeStart(vmID: "vm", libraryPath: "/l", appInstanceID: Fixture.app,
            operationID: Fixture.operationID, started: false,
            observation: .init(phase: .awaitingStartup, target: target), unavailableReason: "deadlineExceeded")
        XCTAssertEqual(pending.text, """
        Couldn’t confirm that vm started.
        Status: Starting
        BridgeVM is still starting the VM. Run `bridgevm app status vm --library '/l'` to follow it.

        """)
    }
}
