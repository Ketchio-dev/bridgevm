import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class LibraryStartupAdmissionTests: XCTestCase {
    func testLoadingRefusesCommandsWithoutReplayingThemWhenModelBecomesReady() async throws {
        let fixture = try LibraryStartupFixture(), probe = LibraryStartupProbe()
        defer { fixture.clean() }
        let startup = fixture.coordinator(probe: probe)
        let load = Task { await startup.load() }
        let entered = await probe.waitForEntry()
        XCTAssertTrue(entered)
        let handlers = NativeRuntimeAppHandlers(appInstanceID: "app",
            validateOwner: { try fixture.owner.validateCurrentOwnership() }, library: { fixture.model })
        func ask<Reply>(_ call: NativeRuntimeCall, as: Reply.Type = Reply.self) throws -> Reply {
            let answer = try handlers.answer(call, expires: .infinity)
            return try XCTUnwrap(answer as? Reply)
        }
        let start = NativeRuntimeCall.start(vmID: "missing", operationID: UUID(), appInstanceID: "app")
        let stop = NativeRuntimeCall.stop(vmID: "missing", run: .init(token: UUID().uuidString, processID: 123), force: false)
        let install = NativeRuntimeCall.install(vmID: "missing", .installStatus)
        let status = NativeRuntimeCall.status(vmID: "missing", savedDigest: nil)
        XCTAssertEqual(try ask(start, as: NativeRuntimeReply<NativeRuntimeStartObservation>.self).reason,
                       "Open the VM library in BridgeVM, then try again.")
        XCTAssertEqual(try ask(stop, as: NativeRuntimeReply<NativeRuntimeStopObservation>.self).reason,
                       NativeRuntimeStopRefused.modelUnavailable.reason)
        XCTAssertEqual(try ask(install, as: NativeInstallResponse.self).refusal, .modelUnavailable)
        XCTAssertThrowsError(try ask(status, as: NativeRuntimeResponse.self)) {
            XCTAssertEqual($0 as? NativeRuntimeError, .snapshotUnavailable)
        }
        XCTAssertNil(fixture.model); XCTAssertEqual(fixture.publications, 0)
        probe.release(); await load.value
        XCTAssertNotNil(startup.model); XCTAssertEqual(fixture.publications, 1)
        XCTAssertEqual(try ask(start, as: NativeRuntimeReply<NativeRuntimeStartObservation>.self).reason?.contains("missing"), true)
        XCTAssertEqual(try ask(stop, as: NativeRuntimeReply<NativeRuntimeStopObservation>.self).reason,
                       NativeRuntimeStopRefused.targetUnavailable.reason)
        XCTAssertEqual(try ask(install, as: NativeInstallResponse.self).refusal, .targetUnavailable)
        XCTAssertTrue(try ask(status, as: NativeRuntimeResponse.self).sessions.isEmpty)
        XCTAssertTrue(startup.model?.cachedControlModels.isEmpty == true)
        XCTAssertFalse(probe.observations.timedOut)
    }
}
