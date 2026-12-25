import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class LibraryModelOwnedRuntimeStartTests: XCTestCase {
    func testMissingPendingInstallAndOtherBackendRefuseWithASentenceBeforeRuntimeFactory() throws {
        for pending in [false, true] {
            let f = try HvfRuntimeWorkAdmissionFixture(); defer { f.clean() }
            var config = f.config(pending: pending)
            if !pending { config.backendKind = "fast-vz" }
            f.save(config); let model = f.library(); let before = try f.snapshot()
            let expected = pending ? HvfWindowsInstallRequest.unfinished
                : BackendKind.unsupportedNotice
            for (id, message) in [(config.slug, expected), ("missing", "No VM has the ID “missing” in this library. Run `bridgevm app list` to find its ID.")] {
                guard case let .refused(reason) = model.requestCLIStart(vmID: id) else { return XCTFail("\(id) was admitted") }
                XCTAssertEqual(reason, message)
            }
            XCTAssertEqual(f.runtimeCreations, 0); XCTAssertEqual(f.access.keyRequests, 0)
            XCTAssertEqual(try f.snapshot(), before)
        }
    }

    /// The app starts what is saved, not a digest of the vm.json the CLI read, so a file
    /// changed in between is not refused with `configurationChanged`.
    func testStartsTheCurrentSavedConfigurationAfterVMJsonChangedOnDisk() async throws {
        let f = try HvfRuntimeWorkAdmissionFixture(); defer { f.clean() }
        let config = f.config(); f.save(config)
        var session: HvfEngineSession?
        let model = LibraryModel(rootURL: f.root, migrateLegacy: false, runtimeSessionFactory: { launch in
            let value = HvfEngineSession(config: launch, repoRoot: f.runtimeRepo,
                processIsRunning: { _ in false }, vtpmKeyProvider: f.access)
            value.guiStartWorker = { _ in .init(result: .failed(.processLaunch, "fixture runner is absent")) }
            session = value; return value
        }, startsModelsAutomatically: false)
        model.reload()
        var changed = config; changed.memMiB = 8192; f.save(changed)
        guard case let .accepted(ticket, started) = model.requestCLIStart(vmID: config.slug) else {
            return XCTFail("CLI start of the saved configuration was refused")
        }
        XCTAssertTrue(started === session)
        XCTAssertEqual(ticket.configuration.ramMiB, 8192)
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while ticket.workerPending, ProcessInfo.processInfo.systemUptime < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        // The start path's own sentence, with the real error text, is what the CLI receives.
        XCTAssertEqual(ticket.outcome?.failureText?.hasSuffix("fixture runner is absent"), true)
    }

    /// The CLI repeats its start for 30 s. The user can stop the VM, start it from another CLI or
    /// reopen BridgeVM in that time.
    func testARepeatedCLIStartNeverStartsTheVMAgain() async throws {
        let f = try HvfRuntimeWorkAdmissionFixture(); defer { f.clean() }
        let config = f.config(); f.save(config)
        var launches = 0
        let model = LibraryModel(rootURL: f.root, migrateLegacy: false, runtimeSessionFactory: { launch in
            let value = HvfEngineSession(config: launch, repoRoot: f.runtimeRepo,
                processIsRunning: { _ in false }, vtpmKeyProvider: f.access)
            value.guiStartWorker = { _ in launches += 1; return .init(result: .failed(.processLaunch, "ended")) }
            return value
        }, startsModelsAutomatically: false)
        model.reload()
        let handlers = NativeRuntimeAppHandlers(appInstanceID: "app", validateOwner: {}, library: { model })
        let reopened = NativeRuntimeAppHandlers(appInstanceID: "reopened", validateOwner: {}, library: { model })
        let first = NativeRuntimeCall.start(vmID: config.slug, operationID: UUID(), appInstanceID: "app")
        let second = NativeRuntimeCall.start(vmID: config.slug, operationID: UUID(), appInstanceID: "app")
        func ask(_ app: NativeRuntimeAppHandlers, _ call: NativeRuntimeCall) async throws -> String? {
            let reply = try app.answer(call, expires: .infinity) as? NativeRuntimeReply<NativeRuntimeStartObservation>
            for _ in 0..<400 where model.hvfRuntimeSession(for: config)?.hasPendingRuntimeStart == true {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            return try XCTUnwrap(reply).reason
        }
        for (app, call, refusal, total) in [(handlers, first, nil, 1), (handlers, first, nil, 1), (handlers, second, nil, 2),
            (handlers, first, NativeRuntimeAppHandlers.startReplaced, 2),
            (reopened, second, NativeRuntimeAppHandlers.startReplaced, 2)] as [(NativeRuntimeAppHandlers, NativeRuntimeCall, String?, Int)] {
            let reason = try await ask(app, call)
            XCTAssertEqual(reason, refusal); XCTAssertEqual(launches, total)
        }
    }

    func testRetainedRuntimeWorkRefusesTheCLIStartLikeTheStartButton() throws {
        let f = try HvfRuntimeWorkAdmissionFixture(); defer { f.clean() }
        let config = f.config(); f.save(config); let model = f.library()
        let session = try f.runtime(config, in: model)
        let reservation = try XCTUnwrap(session.reserveRuntimeMutation(kind: .snapshot))
        defer { session.finishRuntimeMutation(reservation) }
        guard case .refused = model.requestCLIStart(vmID: config.slug) else { return XCTFail("Start ran during a mutation") }
        XCTAssertEqual(f.access.processLookups, 0); XCTAssertEqual(f.access.keyRequests, 0)
        // Delete, Duplicate and Move say what is going on instead of "The VM is running…".
        XCTAssertEqual(model.libraryActionRefusal(for: config),
            "A snapshot of this VM is being created, restored or deleted. Try again when it finishes.")
    }
}
