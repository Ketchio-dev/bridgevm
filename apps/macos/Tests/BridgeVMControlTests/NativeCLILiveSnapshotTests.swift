import XCTest
@testable import BridgeVMControl

final class NativeCLILiveSnapshotTests: XCTestCase {
    private typealias Fixture = NativeRuntimeControlTestSupport

    func testLiveIsExplicitAndDoesNotChangePoweredOffCreation() throws {
        let args = ["snapshot-live", "vm", "--name", "열린 앱"]
        XCTAssertEqual(try NativeCLIOptions.parse(arguments: args).command, .snapshotLive("vm", name: "열린 앱"))
        XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: args + ["--name", "second"]))
        XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: args + ["--snapshot", "old"]))
        XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: ["snapshot-create", "vm", "--live"]))
    }

    func testOneSaveAndOnlyReadOnlyFollowupsUntilPublication() async throws {
        let ticket = UUID()
        actor Calls {
            var starts = 0, reads = 0
            func begin() { starts += 1 }
            func read() -> Int { reads += 1; return reads }
        }
        let calls = Calls()
        let result = try await run { call in
            switch call {
            case let .liveSnapshot(id, run, name):
                XCTAssertEqual(id, "vm")
                XCTAssertEqual(run.token, Fixture.token)
                XCTAssertEqual(name, "열린 앱")
                await calls.begin()
                return .init(observation: .init(ticket: ticket))
            case let .liveSnapshotStatus(_, observed):
                XCTAssertEqual(observed, ticket)
                if await calls.read() == 1 { throw NativeRuntimeError.transportFailure }
                return .init(observation: .init(ticket: ticket, snapshotID: "20261227-102030.snapshot", warning: "Name not saved"))
            default: throw NativeRuntimeError.invalidMessage
            }
        }
        let starts = await calls.starts
        XCTAssertEqual(starts, 1)
        XCTAssertTrue(result.complete)
        XCTAssertEqual(result.snapshotID, "20261227-102030.snapshot")
        XCTAssertTrue(result.text(libraryPath: "/l").contains("Name not saved"))
    }

    func testLostSaveReplyIsNotRetriedAndAnotherTicketCannotConfirmIt() async throws {
        actor Calls {
            var starts = 0
            func begin() { starts += 1 }
        }
        let calls = Calls()
        let lost = try await run { _ in
            await calls.begin()
            throw NativeRuntimeError.transportFailure
        }
        let starts = await calls.starts
        XCTAssertEqual(starts, 1)
        XCTAssertFalse(lost.complete)
        XCTAssertTrue(lost.text(libraryPath: "/l").contains("snapshot-list"))
        let replaced = try await run { call in
            if case .liveSnapshot = call { return .init(observation: .init(ticket: UUID())) }
            return .init(observation: .init(ticket: UUID(), snapshotID: "wrong.snapshot"))
        }
        XCTAssertFalse(replaced.complete)
        XCTAssertNil(replaced.snapshotID)
    }

    func testALostRunIsCheckedInTheSelectedLibrary() async throws {
        let reason = NativeRuntimeStopRefused.notOwned.reason
        let refused = try await run { _ in .init(reason: reason) }
        XCTAssertEqual(refused.unavailableReason, reason)
        XCTAssertEqual(refused.text(libraryPath: "/Volumes/Dev Lab/VMs"),
                       "The app no longer owns this run; check `bridgevm app status vm --library '/Volumes/Dev Lab/VMs'`.\n")
    }

    private func run(_ answer: @escaping @Sendable (NativeRuntimeCall) async throws -> NativeRuntimeReply<NativeLiveSnapshot>)
        async throws -> NativeCLILiveSnapshot {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = try Fixture.owner(root: root) { call, _ in
            guard case .status = call else { return try await answer(call) }
            let session = NativeRuntimeSessionObservation(ownership: .owned, connectionState: "connected",
                acceptedConfigurationDigest: nil, configurationMatch: .unknown,
                ownedProcess: .init(token: Fixture.token, processID: Fixture.target.processID),
                lastOwnedExit: nil, graphicsMode: nil)
            return NativeRuntimeResponse(appInstanceID: Fixture.app, observedAt: 1, sessions: [session])
        }
        defer { owner.close() }
        return await Task.detached { NativeCLILiveSnapshot.run(rootURL: root, id: "vm", name: "열린 앱") }.value
    }
}
