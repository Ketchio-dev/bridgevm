import Foundation
import XCTest
@testable import BridgeVMControl

final class NativeCLIPauseOutcomeTests: XCTestCase {
    private typealias Fixture = NativeRuntimeControlTestSupport

    func testLostReplyAfterPauseIsUnconfirmedAndNeverRetried() async throws {
        actor Owner {
            var applied: [NativeRuntimeCall.Pause] = []
            func apply(_ change: NativeRuntimeCall.Pause) { applied.append(change) }
        }
        let owner = Owner()
        let result = try await run(paused: true) { change in
            await owner.apply(change)
            throw NativeRuntimeError.transportFailure // Close the socket without replying.
        }
        let applied = await owner.applied
        XCTAssertEqual(applied, [.pause])
        XCTAssertEqual(result.target, Fixture.target)
        XCTAssertNil(result.requested)
        XCTAssertNil(try json(result)["requested"])
        XCTAssertEqual(result.unavailableReason, "transportFailure")
        XCTAssertTrue(result.text.contains("couldn’t confirm"))
        XCTAssertTrue(result.text.contains("Check the VM"))
    }

    func testARefusalSaysWhyAndAnAcceptedRequestSaysOnlyThat() async throws {
        let refused = try await run(paused: true) { _ in .init(reason: "Wait until the VM is running.") }
        XCTAssertEqual(try json(refused)["requested"] as? Bool, false)
        XCTAssertEqual(refused.text, "Wait until the VM is running.\n")
        let accepted = try await run(paused: false) { change in
            XCTAssertEqual(change, .resume)
            return .init(observation: true)
        }
        XCTAssertEqual(try json(accepted)["requested"] as? Bool, true)
        XCTAssertNil(accepted.unavailableReason)
        XCTAssertEqual(accepted.text, "Resume requested for vm.\n")
    }

    func testNoOwnerMeansNoRequestWasSent() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let result = NativeCLIRuntimePause.run(rootURL: root, id: "vm", operation: .pause)
        XCTAssertEqual(try json(result)["requested"] as? Bool, false)
        XCTAssertNil(result.target)
        XCTAssertEqual(result.unavailableReason, "ownerUnavailable")
    }

    private func json(_ result: NativeCLIRuntimePause) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as? [String: Any])
    }

    private func run(paused: Bool, answer: @escaping @Sendable (NativeRuntimeCall.Pause) async throws -> NativeRuntimeReply<Bool>)
        async throws -> NativeCLIRuntimePause {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = try Fixture.owner(root: root) { call, _ in
            if case let .pause(_, _, change) = call { return try await answer(change) }
            let session = NativeRuntimeSessionObservation(ownership: .owned, connectionState: "connected",
                acceptedConfigurationDigest: nil, configurationMatch: .unknown,
                ownedProcess: .init(token: Fixture.token, processID: Fixture.target.processID),
                lastOwnedExit: nil, graphicsMode: nil)
            return NativeRuntimeResponse(appInstanceID: Fixture.app, observedAt: 1, sessions: [session])
        }
        defer { owner.close() }
        return await Task.detached {
            NativeCLIRuntimePause.run(rootURL: root, id: "vm", operation: paused ? .pause : .resume)
        }.value
    }
}
