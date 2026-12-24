import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class NativeInstallOperationStoreTests: XCTestCase {
    func testSameAndConcurrentOperationReuseOneReservation() throws {
        let store = NativeInstallOperationStore(), firstID = UUID(), secondID = UUID()
        guard case let .accepted(first) = store.reserve(vmID: "vm", operationID: firstID, now: 1)
        else { return XCTFail("expected admission") }
        guard case let .existing(same) = store.reserve(vmID: "vm", operationID: firstID, now: 2)
        else { return XCTFail("expected idempotent result") }
        guard case let .existing(concurrent) = store.reserve(vmID: "vm", operationID: secondID, now: 3)
        else { return XCTFail("expected existing work") }
        XCTAssertTrue(first === same); XCTAssertTrue(first === concurrent)
        XCTAssertEqual(try first.observation().acceptedUptime, 1)
        XCTAssertTrue(store.isActive(vmID: "vm", excluding: nil))
    }

    func testTerminalFailureAllowsNewExplicitRetry() throws {
        let store = NativeInstallOperationStore(), firstID = UUID(), retryID = UUID()
        guard case let .accepted(first) = store.reserve(vmID: "vm", operationID: firstID)
        else { return XCTFail("expected admission") }
        first.fail("failed")
        guard case let .existing(replayed) = store.reserve(vmID: "vm", operationID: firstID)
        else { return XCTFail("expected terminal replay") }
        guard case let .accepted(retry) = store.reserve(vmID: "vm", operationID: retryID)
        else { return XCTFail("expected retry") }
        XCTAssertTrue(first === replayed); XCTAssertFalse(first === retry)
        XCTAssertTrue(store.isActive(vmID: "vm", excluding: nil))
    }

    func testCapacityEvictsCompletedHistoryBeforeRefusingNewWork() throws {
        let store = NativeInstallOperationStore(capacity: 2)
        guard case .accepted = store.reserve(vmID: "live", operationID: UUID(), now: 1),
              case let .accepted(completed) = store.reserve(vmID: "done", operationID: UUID(), now: 2)
        else { return XCTFail("expected two admissions") }
        let session = HvfWindowsInstallSession(plan: HvfWindowsInstallTestSupport.plan())
        session.stage = .preparingSource
        completed.adopt(session)
        session.finish(.done); session.onCompleted?()
        store.complete(vmID: "done", session: session)
        XCTAssertEqual(try completed.observation().phase, .done)

        guard case .accepted = store.reserve(vmID: "new", operationID: UUID(), now: 3),
              case .failure(.targetUnavailable) = store.operation(vmID: "done")
        else { return XCTFail("expected completed history to be evicted") }
        XCTAssertTrue(store.isActive(vmID: "live", excluding: nil))
        XCTAssertTrue(store.isActive(vmID: "new", excluding: nil))
    }

    func testCapacity() throws {
        let store = NativeInstallOperationStore(capacity: 1)
        guard case .accepted = store.reserve(vmID: "vm", operationID: UUID())
        else { return XCTFail("expected admission") }
        guard case .refused(.ledgerFull) = store.reserve(vmID: "other", operationID: UUID())
        else { return XCTFail("expected capacity refusal") }
    }
}
