import Foundation
import XCTest
@testable import BridgeVMControl

final class NativeCLIPauseOutcomeTests: XCTestCase {
    private typealias Fixture = NativeRuntimeControlTestSupport

    func testLostReplyAfterPauseIsUnconfirmedAndNeverRetried() async throws {
        actor Owner {
            var applied: [NativeRuntimeControlRequest.Operation] = []
            func apply(_ request: NativeRuntimeControlRequest) { applied.append(request.operation) }
        }
        let owner = Owner()
        let result = try await run(paused: true) { request, _ in
            await owner.apply(request)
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

    func testBareRefusalAndOwnerChangeAreConfirmed() async throws {
        let refused = try await run(paused: false) { request, _ in
            XCTAssertEqual(request.operation, .resume)
            return Fixture.response(request, refusal: .refused)
        }
        XCTAssertEqual(try json(refused)["requested"] as? Bool, false)
        XCTAssertEqual(refused.unavailableReason, "refused")
        XCTAssertTrue(refused.text.contains("refused"))

        let changed = try await run(paused: true) { request, _ in
            Fixture.response(request, refusal: .ownerChanged)
        }
        XCTAssertEqual(changed.requested, false)
        XCTAssertTrue(changed.text.contains("restarted"))
        XCTAssertTrue(changed.text.contains("again"))
    }

    func testAcceptedResumeReportsOnlyTheRequest() async throws {
        let result = try await run(paused: false) { request, _ in
            .init(schema: NativeRuntimeControlCodec.responseSchema, scope: NativeRuntimeControlCodec.scope,
                  requestID: request.requestID, library: request.library, vmID: request.vmID, appInstanceID: Fixture.app,
                  requestedOperationID: request.operationID, target: request.target,
                  disposition: .requested, observation: nil, refusal: nil, reason: nil)
        }
        XCTAssertEqual(try json(result)["requested"] as? Bool, true)
        XCTAssertNil(result.unavailableReason)
        XCTAssertEqual(result.text, "Resume requested for vm.\n")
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

    private func run(paused: Bool, control: @escaping NativeRuntimeRequestRouter.ControlHandler)
        async throws -> NativeCLIRuntimePause {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try NativeRuntimeLibraryHandle.open(rootURL: root, create: true)
        let owner = try NativeRuntimeOwner(library: library)
        defer { owner.close() }
        try owner.start(controlHandler: control) { request in
            let session = NativeRuntimeSessionObservation(ownership: .owned, connectionState: "connected",
                acceptedConfigurationDigest: nil, configurationMatch: .unknown,
                ownedProcess: .init(token: Fixture.token, processID: Fixture.target.processID),
                lastOwnedExit: nil, graphicsMode: nil)
            return .init(schema: NativeRuntimeCodec.responseSchema, requestID: request.requestID,
                library: library.identity, vmID: request.vmID, appInstanceID: Fixture.app,
                observedAt: NativeRuntimeTransport.now, scope: NativeRuntimeCodec.scope, sessions: [session])
        }
        return await Task.detached {
            NativeCLIRuntimePause.run(rootURL: root, id: "vm", operation: paused ? .pause : .resume)
        }.value
    }
}
