import Foundation
import XCTest
@testable import BridgeVMControl

/// A CLI start still preparing (e.g. waiting on a keychain prompt) must not read as Stopped in `status`.
@MainActor
final class NativeCLIStatusPendingStartTests: XCTestCase {
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock(); private var released = false
        var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return released }
        func open() { lock.lock(); released = true; lock.unlock() }
    }

    func testStatusSaysPreparingToStartWhileCLIStartIsPending() async throws {
        let f = try HvfRuntimeWorkAdmissionFixture(); defer { f.clean() }
        let config = f.config(); f.save(config)
        let gate = Gate()
        defer { gate.open() }
        let model = LibraryModel(rootURL: f.root, migrateLegacy: false, runtimeSessionFactory: { launch in
            let value = HvfEngineSession(config: launch, repoRoot: f.runtimeRepo,
                processIsRunning: { _ in false }, vtpmKeyProvider: f.access)
            value.guiStartWorker = { _ in
                while !gate.isOpen { try? await Task.sleep(nanoseconds: 5_000_000) }
                return .init(result: .failed(.processLaunch, "gated fixture start"))
            }
            return value
        }, startsModelsAutomatically: false)
        model.reload()
        let library = try NativeRuntimeLibraryHandle.open(rootURL: f.root, create: false)
        let owner = try NativeRuntimeOwner(library: library)
        defer { owner.close() }
        let appInstanceID = UUID().uuidString
        let handlers = NativeRuntimeAppRequestHandlers(appInstanceID: appInstanceID, library: library.identity,
            validateOwner: { [owner] in try owner.validateCurrentOwnership() }, retainedModel: { [model] in model })
        try handlers.serve(owner: owner) { [model, library] request in
            try await NativeRuntimeAppObservation.response(request, library: library.identity,
                appInstanceID: appInstanceID, retainedModel: model)
        }

        guard case let .accepted(ticket, session) = model.requestCLIStart(vmID: config.slug) else {
            return XCTFail("CLI start was refused")
        }
        XCTAssertTrue(session.hasPendingRuntimeStart)
        XCTAssertEqual(LibraryDashboardRuntimeState(session: session, observedRunning: false).title, "Preparing to start")

        let root = f.root, id = config.slug
        let status = await Task.detached { NativeCLIRuntimeStatus.snapshot(rootURL: root, id: id) }.value
        XCTAssertTrue(status.complete, "\(status)")
        XCTAssertTrue(status.text.contains("State: Preparing to start"), status.text)
        XCTAssertFalse(status.text.contains("Stopped"), status.text)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: NativeRuntimeCodec.encode(status)) as? [String: Any])
        XCTAssertNotEqual(json["runtimeState"] as? String, "unobserved", "\(json)")
        // Stop says to wait for the start instead of "nothing to stop", and leaves the start alone.
        let stop = await Task.detached { NativeCLIRuntimeStop.run(rootURL: root, id: id) }.value
        XCTAssertFalse(stop.complete)
        XCTAssertFalse(stop.text.contains("nothing to stop"), stop.text)
        XCTAssertTrue(stop.text.contains("preparing to start"), stop.text)
        XCTAssertTrue(session.hasPendingRuntimeStart)

        gate.open()
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while ticket.workerPending, ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(session.hasPendingRuntimeStart)
    }
}
