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
            let expected = pending ? LibraryModel.missingBundleRefusal(config)!
                : BackendKind.unsupportedNotice
            for (id, message) in [(config.slug, expected), ("missing", "No VM has the ID “missing” in this library. Run `bridgevm app list` to find its ID.")] {
                guard case let .refused(reason) = model.requestCLIStart(vmID: id) else { return XCTFail("\(id) was admitted") }
                XCTAssertEqual(reason, message)
            }
            XCTAssertEqual(f.runtimeCreations, 0); XCTAssertEqual(f.access.keyRequests, 0)
            XCTAssertEqual(try f.snapshot(), before)
        }
    }

    func testCLIStartAfterReopeningAnInterruptedSaveRefusesWithReadinessGuidance() throws {
        let f = try HvfRuntimeWorkAdmissionFixture(); defer { f.clean() }
        let config = f.config(pending: true)
        f.save(config)
        f.saveRequest(config)
        let files = HvfWindowsInstallFiles(bundlePath: config.bundlePath)
        try FileManager.default.createDirectory(at: files.staging, withIntermediateDirectories: true)
        try Data().write(to: files.installed)

        // The launch scan can’t finish the save without the disk.
        let model = f.library()
        let before = try f.snapshot()
        let readiness = try NativeCLIReadiness.snapshot(rootURL: f.root, id: config.slug, repoRoot: f.runtimeRepo)
        let summary = try XCTUnwrap(readiness.launchBlockers.first?.summary)
        XCTAssertTrue(summary.contains("Finish Saving"))
        guard case let .refused(reason) = model.requestCLIStart(vmID: config.slug) else {
            return XCTFail("An interrupted save must block startup")
        }
        XCTAssertEqual(reason, summary)
        XCTAssertEqual(try f.snapshot(), before)

        try FileManager.default.removeItem(at: files.pendingRequest)
        let withoutRequest = try f.snapshot()
        XCTAssertFalse(model.canShowWindowsInstall(for: config))
        guard case let .refused(missing) = model.requestCLIStart(vmID: config.slug) else {
            return XCTFail("A missing request cannot start Windows")
        }
        XCTAssertTrue(missing.contains("Check Again"), missing)
        XCTAssertFalse(missing.contains("Finish Saving"), missing)
        XCTAssertEqual(f.runtimeCreations, 0)
        XCTAssertEqual(f.installCreations, 0)
        XCTAssertEqual(try f.snapshot(), withoutRequest)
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

    func testCLIStartWaitsForResumeNotGuestBootAndRejectsAnEndedRunner() async throws {
        enum Mode { case cold, resumed, linuxResume, refused, staleCopies }
        for mode in [Mode.cold, .resumed, .linuxResume, .refused, .staleCopies] {
            let f = try HvfRuntimeWorkAdmissionFixture(); defer { f.clean() }
            let runner = try HvfOwnedRuntimeControllerTests.Fixture(); defer { runner.clean() }
            var config = f.config()
            if mode == .linuxResume || mode == .refused { config.bootMode = "linux-hvf" }
            f.save(config)
            let model = f.library()
            let session = try XCTUnwrap(model.hvfRuntimeSession(for: config))
            let state = HvfSuspend.stateURL(bundlePath: config.bundlePath)
            if mode != .cold && mode != .staleCopies {
                try FileManager.default.createDirectory(at: state.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("saved".utf8).write(to: state)
            }
            let spawn = runner.spawn(session.config)
            session.guiStartWorker = { _ in .init(result: .owned(spawn)) }
            let handlers = NativeRuntimeAppHandlers(appInstanceID: "app", validateOwner: {}, library: { model })
            let call = NativeRuntimeCall.start(vmID: config.slug, operationID: UUID(), appInstanceID: "app")
            func observe() throws -> NativeRuntimeStartObservation {
                let reply = try handlers.answer(call, expires: .infinity) as? NativeRuntimeReply<NativeRuntimeStartObservation>
                return try XCTUnwrap(reply?.observation)
            }
            XCTAssertEqual(try observe().phase, .preparing)
            if mode == .resumed { session.handle(.unknown("BVSUSPEND resumed ms=10 cpus=2")) } // Previous run, before adoption.
            for _ in 0..<400 where session.hasPendingRuntimeStart { try await Task.sleep(nanoseconds: 5_000_000) }
            let controller = try XCTUnwrap(session.ownedController)
            defer { session.timer?.invalidate(); controller.closeOwnerChannel() }
            controller.receive(.ready)
            if mode == .staleCopies {
                // Simulate process termination arriving before the last stdout event on the same ticket.
                let delayed = runner.controller
                XCTAssertEqual(delayed.identity, controller.identity)
                session.ownedController = delayed
                delayed.receive(.ready)
                try await runner.exit()
                XCTAssertEqual(try observe().phase, .awaitingStartup)
                delayed.receive(.complete(failure: "rollbackCleanupFailed"))
                XCTAssertEqual(try observe().phase, .failed)
                XCTAssertEqual(try observe().failure, HvfRollback.cleanupFailure)
                continue
            }
            controller.receive(.helperStarted(pid: 1235, generation: 0))
            if mode != .cold { XCTAssertEqual(try observe().phase, .awaitingStartup) }
            if mode == .refused {
                session.handle(.unknown("BVSUSPEND refused: a file the VM uses is missing: /private/example.iso"))
                let failed = try observe()
                XCTAssertEqual(failed.phase, .failed)
                let message = try XCTUnwrap(failed.failure)
                XCTAssertTrue(message.contains("original"))
                XCTAssertFalse(message.contains("example.iso"))
                controller.receive(.complete(failure: "helperFailed"))
                XCTAssertEqual(try observe(), failed)
                session.ownedController = nil
                XCTAssertFalse(try XCTUnwrap(observe().failure).contains("original"))
            } else {
                if mode != .cold {
                    try FileManager.default.removeItem(at: state)
                    XCTAssertEqual(try observe().phase, .awaitingStartup) // Rename alone isn't a committed resume.
                    session.handle(.unknown("BVSUSPEND resumed-pending"))
                    XCTAssertEqual(try observe().phase, .awaitingStartup)
                    session.handle(.unknown("BVSUSPEND resumed ms=100 cpus=2"))
                    XCTAssertEqual(session.pauseNotice, mode == .linuxResume ? HvfLinuxGuest.clockNotice : nil)
                }
                XCTAssertEqual(try observe().phase, .started)
                if mode == .resumed {
                    session.handle(.unknown(HvfGuestResetRecord.processRecreation))
                    XCTAssertEqual(try observe().phase, .awaitingStartup, "Log arrived before reaping")
                }
                controller.receive(.helperReaped)
                XCTAssertEqual(try observe().phase, .awaitingStartup)
                controller.receive(.helperStarted(pid: 1236, generation: 1))
                if mode != .resumed {
                    XCTAssertEqual(try observe().phase, .awaitingStartup, "New helper arrived before the log")
                    session.handle(.unknown(HvfGuestResetRecord.processRecreation))
                }
                XCTAssertEqual(try observe().helperPID, 1236)
                if mode == .cold {
                    _ = controller.requestStop(target: controller.identity, operationID: UUID())
                    XCTAssertEqual(try observe().phase, .failed)
                }
                controller.receive(.complete(failure: nil))
                XCTAssertEqual(try observe().phase, .failed)
            }
        }
    }

    func testANewRunRemovesAFileCopyThatACrashCutShort() async throws {
        let f = try HvfRuntimeWorkAdmissionFixture(); defer { f.clean() }
        let runner = try HvfOwnedRuntimeControllerTests.Fixture(); defer { runner.clean() }
        let config = f.config(); f.save(config)
        let model = f.library()
        let session = try XCTUnwrap(model.hvfRuntimeSession(for: config))
        let left = URL(fileURLWithPath: session.config.ctlFilePath).deletingLastPathComponent()
            .appendingPathComponent("drops/cut-short/movie.mov")
        try FileManager.default.createDirectory(at: left.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("part".utf8).write(to: left)
        let spawn = runner.spawn(session.config)
        session.guiStartWorker = { _ in .init(result: .owned(spawn)) }
        let handlers = NativeRuntimeAppHandlers(appInstanceID: "app", validateOwner: {}, library: { model })
        _ = try handlers.answer(.start(vmID: config.slug, operationID: UUID(), appInstanceID: "app"), expires: .infinity)
        for _ in 0..<400 where session.hasPendingRuntimeStart { try await Task.sleep(nanoseconds: 5_000_000) }
        let controller = try XCTUnwrap(session.ownedController)
        defer { session.timer?.invalidate(); controller.closeOwnerChannel() }
        XCTAssertFalse(FileManager.default.fileExists(atPath: left.path))
    }

    func testColdStartReportsOnlyKnownDiskFailures() async throws {
        for copy in [false, true] {
            let f = try HvfRuntimeWorkAdmissionFixture(); defer { f.clean() }
            let runner = try HvfOwnedRuntimeControllerTests.Fixture(); defer { runner.clean() }
            var config = f.config(); config.rollbackEnabled = copy; f.save(config)
            let model = f.library()
            let session = try XCTUnwrap(model.hvfRuntimeSession(for: config))
            let spawn = runner.spawn(session.config)
            session.guiStartWorker = { _ in .init(result: .owned(spawn)) }
            let handlers = NativeRuntimeAppHandlers(appInstanceID: "app", validateOwner: {}, library: { model })
            let call = NativeRuntimeCall.start(vmID: config.slug, operationID: UUID(), appInstanceID: "app")
            func observe() throws -> NativeRuntimeStartObservation {
                let reply = try handlers.answer(call, expires: .infinity) as? NativeRuntimeReply<NativeRuntimeStartObservation>
                return try XCTUnwrap(reply?.observation)
            }
            XCTAssertEqual(try observe().phase, .preparing)
            for _ in 0..<400 where session.hasPendingRuntimeStart { try await Task.sleep(nanoseconds: 5_000_000) }
            let controller = try XCTUnwrap(session.ownedController)
            defer { session.timer?.invalidate(); controller.closeOwnerChannel() }
            if copy {
                controller.receive(.ready)
                controller.receive(.helperStarted(pid: 1235, generation: 0))
                session.handle(.unknown("BVROLLBACK failed: can't clone files /private/disk"))
            } else {
                controller.receive(.complete(failure: "mediaAdmissionFailed"))
            }
            let failed = try observe()
            XCTAssertEqual(failed.phase, .failed)
            let message = try XCTUnwrap(failed.failure)
            XCTAssertTrue(message.contains(copy ? "APFS" : "writable and not in use"), message)
            XCTAssertFalse(message.contains("private"))
            if copy {
                session.startRefusal = message + " /private/disk"
                XCTAssertEqual(try observe().failure, "Couldn’t confirm startup. Check the VM’s status in BridgeVM.")
            }
        }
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
            "A snapshot operation is in progress. Try again when it finishes.")
    }
}
