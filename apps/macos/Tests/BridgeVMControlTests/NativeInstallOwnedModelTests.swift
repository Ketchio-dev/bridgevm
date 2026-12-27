import XCTest
@testable import BridgeVMControl

@MainActor
final class NativeInstallOwnedModelTests: XCTestCase {
    private func waitForSession(_ fixture: HvfWindowsInstallStoreFixture,
                                library: LibraryModel, slug: String) async -> HvfWindowsInstallSession? {
        for _ in 0..<200 {
            if let session = library.windowsInstallSessions.record(for: slug)?.session,
               session.stage == .preparingSource { return session }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return nil
    }

    /// Stand in for durable publication, then exercise the real callback without booting the queued installer.
    private func publishCompletion(_ session: HvfWindowsInstallSession, config: VMConfig,
                                   fixture: HvfWindowsInstallStoreFixture) throws -> VMConfig {
        var finished = config
        finished.installPending = false
        let bundle = URL(fileURLWithPath: config.bundlePath)
        try FileManager.default.moveItem(
            at: bundle.appendingPathComponent(HvfWindowsInstallRequest.fileName),
            to: bundle.appendingPathComponent(HvfWindowsInstallRequest.doneFileName))
        XCTAssertTrue(VMLibrary.save(finished, rootURL: fixture.root))
        session.appendLog("Windows installation complete."); session.finish(.done); session.onCompleted?()
        return finished
    }

    func testAFailedInstallDoesNotFollowAReplacementRequestOrBundle() async throws {
        let fixture = HvfWindowsInstallStoreFixture(), config = fixture.config()
        defer { fixture.clean() }
        try fixture.save(config)
        let library = fixture.library()
        fixture.validator.setError("Previous install failed")
        func fail() async throws {
            let session = library.windowsInstallSession(for: config)
            let task = try XCTUnwrap(session.start())
            await task.value
            session.appendLog("previous setup log")
            XCTAssertEqual(try library.requestOwnedInstall(vmID: config.slug, .installStatus).observation?.phase, .failed)
        }
        func noOldStatus() {
            XCTAssertThrowsError(try library.requestOwnedInstall(vmID: config.slug, .installStatus)) {
                XCTAssertEqual($0 as? NativeInstallRefusal, .targetUnavailable)
            }
        }
        try await fail()
        try fixture.save(config, diskGiB: 96)
        noOldStatus() // same vm.json; the installation request changed
        try await fail()
        let bundle = URL(fileURLWithPath: config.bundlePath), backup = fixture.root.appendingPathComponent("old")
        try FileManager.default.moveItem(at: bundle, to: backup)
        try FileManager.default.copyItem(at: backup, to: bundle)
        noOldStatus() // same request, different VM folder
        library.reload()
        let panel = library.windowsInstallSession(for: config)
        XCTAssertEqual(panel.stage, .idle)
        XCTAssertTrue(panel.logLines.isEmpty, "The replacement must not show the other VM’s setup log")
    }

    func testStatusShowsTheAcceptedImageEvenIfTheRequestChangesWhileRunning() async throws {
        let fixture = HvfWindowsInstallStoreFixture(), config = fixture.config()
        defer { fixture.clean() }
        try fixture.save(config)
        var request = try HvfWindowsInstallRequest.read(bundlePath: config.bundlePath)
        request.edition = 3
        request.editionName = "윈도우\nPro"
        XCTAssertTrue(request.save(bundlePath: config.bundlePath))
        let library = fixture.library()
        let session = library.windowsInstallSession(for: config)
        let start = try XCTUnwrap(session.start())
        await start.value
        try fixture.save(config)
        let response = try library.requestOwnedInstall(vmID: config.slug, .installStatus)
        let result = NativeCLIInstallResult(command: "installStatus", vmID: config.slug, libraryPath: fixture.root.path,
            appInstanceID: nil, disposition: response.disposition, observation: response.observation,
            unavailableReason: nil, complete: true)
        XCTAssertTrue(result.text.contains("Edition: Image 3: 윈도우\\nPro"), result.text)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as? [String: Any])
        let observation = try XCTUnwrap(json["observation"] as? [String: Any])
        XCTAssertEqual(observation["editionIndex"] as? Int, 3)
        XCTAssertEqual(observation["editionName"] as? String, "윈도우\nPro")
        XCTAssertNil(observation["isoPath"])
        await fixture.finishCancelled(session)
        XCTAssertThrowsError(try library.requestOwnedInstall(vmID: config.slug, .installStatus),
                             "the previous attempt ended and the request has changed")
    }

    func testMediaProgressSurvivesRollingLogsButDoesNotFollowTheNextPhase() async throws {
        let fixture = HvfWindowsInstallStoreFixture(), config = fixture.config()
        defer { fixture.clean() }
        try fixture.save(config)
        let library = fixture.library()
        let session = library.windowsInstallSession(for: config)
        let start = try XCTUnwrap(session.start())
        await start.value
        session.appendLog("[build-src] copied 17% of the Windows image")
        for _ in 0..<410 { session.appendLog("unrelated") }
        func status() throws -> NativeCLIInstallResult {
            let response = try library.requestOwnedInstall(vmID: config.slug, .installStatus)
            return NativeCLIInstallResult(command: "installStatus", vmID: config.slug, libraryPath: fixture.root.path,
                appInstanceID: nil, disposition: response.disposition, observation: response.observation,
                unavailableReason: nil, complete: true)
        }
        let result = try status()
        XCTAssertTrue(result.text.contains("Copying Windows from the ISO… 17%"))
        XCTAssertTrue(result.text.contains("Elapsed:"))
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as? [String: Any]
        let observation = try XCTUnwrap(encoded?["observation"] as? [String: Any])
        XCTAssertEqual(observation["sourceActivity"] as? String, "Copying Windows from the ISO… 17%")
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(observation["elapsedSeconds"] as? Int), 0)
        session.stage = .installing
        XCTAssertFalse(try status().text.contains("17%"))
        await fixture.finishCancelled(session)
        XCTAssertFalse(try status().text.contains("Elapsed:"))
    }

    func testRetryWhileCancellationIsPendingDoesNotReportSuccess() async throws {
        let fixture = HvfWindowsInstallStoreFixture(), config = fixture.config()
        defer { fixture.clean() }
        try fixture.save(config)
        let library = fixture.library(), root = fixture.root, id = config.slug
        let owner = try NativeRuntimeControlTestSupport.owner(library)
        defer { owner.close() }
        func request(_ operation: NativeRuntimeCall.Install) async -> NativeCLIInstallResult {
            await Task.detached { NativeCLIInstall.run(rootURL: root, id: id, operation: operation) }.value
        }
        let session = library.windowsInstallSession(for: config)
        let start = try XCTUnwrap(session.start())
        await start.value
        let cancel = await request(.installCancel)
        XCTAssertTrue(cancel.complete, cancel.text)
        let retry = await request(.install)
        XCTAssertFalse(retry.complete, retry.text)
        XCTAssertEqual(retry.observation?.phase, .cancelling)
        XCTAssertFalse(retry.text.contains("already running"))
        XCTAssertTrue(retry.text.contains("install-status") && retry.text.contains("retry"), retry.text)
        XCTAssertEqual(fixture.jobs.count, 1)
        await fixture.finishCancelled(session)
        let stopped = await request(.installStatus)
        XCTAssertTrue(stopped.complete)
        XCTAssertEqual(stopped.observation?.phase, .cancelled)
    }

    func testAcceptedInstallStartsOneRetainedSessionAndCanBeCancelled() async throws {
        let fixture = HvfWindowsInstallStoreFixture(), config = fixture.config()
        defer { fixture.clean() }
        try fixture.save(config)
        let library = fixture.library()

        let accepted = try library.requestOwnedInstall(vmID: config.slug, .install)
        XCTAssertEqual(accepted.disposition, .accepted)
        let existing = try library.requestOwnedInstall(vmID: config.slug, .install)
        XCTAssertEqual(existing.disposition, .existing)
        XCTAssertEqual(existing.observation?.operationID, accepted.observation?.operationID)
        let observedSession = await waitForSession(fixture, library: library, slug: config.slug)
        let session = try XCTUnwrap(observedSession)
        XCTAssertEqual(try library.requestOwnedInstall(vmID: config.slug, .installStatus).observation?.phase, .preparingSource)
        XCTAssertEqual(fixture.made, 1)

        XCTAssertEqual(try library.requestOwnedInstall(vmID: config.slug, .installStatus).disposition, .status)
        XCTAssertEqual(try library.requestOwnedInstall(vmID: config.slug, .installCancel).disposition, .cancelAccepted)
        XCTAssertEqual(try library.requestOwnedInstall(vmID: config.slug, .installStatus).observation?.phase, .cancelling)
        await fixture.finishCancelled(session)
        XCTAssertEqual(try library.requestOwnedInstall(vmID: config.slug, .installStatus).observation?.phase, .cancelled)
    }

    /// Another window's work on the VM, or an unreadable request, says so and starts nothing.
    func testAnInstallThatCannotStartSaysWhy() throws {
        let fixture = HvfWindowsInstallStoreFixture(), config = fixture.config()
        defer { fixture.clean() }
        try fixture.save(config)
        let library = fixture.library()
        try Data("{".utf8).write(to: URL(fileURLWithPath: config.bundlePath).appendingPathComponent(HvfWindowsInstallRequest.fileName))
        let failed = try XCTUnwrap(library.requestOwnedInstall(vmID: config.slug, .install).observation)
        XCTAssertEqual(failed.phase, .failed)
        XCTAssertEqual(failed.failure, LibraryModel.unreadableInstallRequest)
        XCTAssertNil(library.libraryActionRefusal(for: config))
    }

    /// Finalization saves installPending = false before the install reports done, and install-status then
    /// failed with unsupportedTarget, so the CLI could never see `done`.
    func testStatusStillAnswersAfterTheInstallSavedItsFinishedConfiguration() async throws {
        let fixture = HvfWindowsInstallStoreFixture(), config = fixture.config()
        defer { fixture.clean() }
        try fixture.save(config)
        let library = fixture.library()
        let accepted = try library.requestOwnedInstall(vmID: config.slug, .install)
        let observedSession = await waitForSession(fixture, library: library, slug: config.slug)
        let session = try XCTUnwrap(observedSession)
        var finished = config
        finished.installPending = false
        try fixture.save(finished)

        let result = try library.requestOwnedInstall(vmID: config.slug, .installStatus)
        XCTAssertEqual(result.disposition, .status)
        XCTAssertEqual(result.observation?.operationID, accepted.observation?.operationID)
        XCTAssertEqual(try library.requestOwnedInstall(vmID: config.slug, .installCancel).disposition, .cancelAccepted)
        await fixture.finishCancelled(session)
    }

    func testInstallStatusReportsDoneAfterCompletionReload() async throws {
        let fixture = HvfWindowsInstallStoreFixture(), config = fixture.config()
        defer { fixture.clean() }
        try fixture.save(config)
        let library = fixture.library()
        let accepted = try library.requestOwnedInstall(vmID: config.slug, .install)
        let observedSession = await waitForSession(fixture, library: library, slug: config.slug)
        let session = try XCTUnwrap(observedSession)

        let finished = try publishCompletion(session, config: config, fixture: fixture)
        XCTAssertEqual(library.vms.first { $0.slug == config.slug }?.installPending, false)
        XCTAssertNil(library.windowsInstallSessions.record(for: config.slug))

        let result = try library.requestOwnedInstall(vmID: config.slug, .installStatus)
        XCTAssertEqual(result.disposition, .status)
        XCTAssertEqual(result.observation?.operationID, accepted.observation?.operationID)
        let observation = try XCTUnwrap(result.observation)
        XCTAssertEqual(observation.phase, .done)
        XCTAssertFalse(observation.canCancel)
        XCTAssertTrue(observation.logTail.contains("Windows installation complete."))

        XCTAssertThrowsError(try library.requestOwnedInstall(vmID: config.slug, .installCancel)) {
            XCTAssertEqual($0 as? NativeInstallRefusal, .cancellationUnavailable)
        }
        XCTAssertThrowsError(try library.requestOwnedInstall(vmID: config.slug, .install)) {
            XCTAssertEqual($0 as? NativeInstallRefusal, .unsupportedTarget)
        }

        // A new app instance must not manufacture a receipt from the existing done marker.
        XCTAssertThrowsError(try fixture.library().requestOwnedInstall(vmID: config.slug, .installStatus)) {
            XCTAssertEqual($0 as? NativeInstallRefusal, .targetUnavailable)
        }

        try fixture.removeRegistration(finished)
        library.reload()
        XCTAssertThrowsError(try library.requestOwnedInstall(vmID: config.slug, .installStatus)) {
            XCTAssertEqual($0 as? NativeInstallRefusal, .targetUnavailable)
        }
    }

    func testCompletedGUIInstallStatusRejectsSamePathBundleReplacementWithoutReload() async throws {
        let fixture = HvfWindowsInstallStoreFixture(), config = fixture.config()
        defer { fixture.clean() }
        try fixture.save(config)
        let library = fixture.library()
        let session = library.windowsInstallSession(for: config)
        let started = try XCTUnwrap(session.start())
        await started.value
        let adopted = try library.requestOwnedInstall(vmID: config.slug, .installStatus).observation
        let finished = try publishCompletion(session, config: config, fixture: fixture)
        let done = try library.requestOwnedInstall(vmID: config.slug, .installStatus).observation
        XCTAssertEqual(done?.operationID, adopted?.operationID)
        XCTAssertEqual(done?.phase, .done)

        // Leave vm.json and the done marker unchanged, but replace the bundle directory.
        let manager = FileManager.default
        let bundle = URL(fileURLWithPath: config.bundlePath)
        let original = bundle.deletingLastPathComponent().appendingPathComponent("original-bundle")
        try manager.moveItem(at: bundle, to: original)
        try manager.copyItem(at: original, to: bundle)
        XCTAssertEqual(try NativeCLIStatusConfigReader.read(library: .open(rootURL: fixture.root, create: false), id: config.slug), finished)
        XCTAssertThrowsError(try library.requestOwnedInstall(vmID: config.slug, .installStatus)) {
            XCTAssertEqual($0 as? NativeInstallRefusal, .targetUnavailable)
        }
    }

    /// The CLI publishes vm.json while the app is running; install must find it without a relaunch.
    func testInstallAcceptsAVMPublishedAfterTheAppLaunched() async throws {
        let fixture = HvfWindowsInstallStoreFixture(), config = fixture.config()
        defer { fixture.clean() }
        let library = fixture.library()
        XCTAssertFalse(library.vms.contains { $0.slug == config.slug })
        try fixture.save(config)

        let accepted = try library.requestOwnedInstall(vmID: config.slug, .install)
        XCTAssertEqual(accepted.disposition, .accepted)
        let observedSession = await waitForSession(fixture, library: library, slug: config.slug)
        let session = try XCTUnwrap(observedSession)
        XCTAssertEqual(try library.requestOwnedInstall(vmID: config.slug, .installCancel).disposition, .cancelAccepted)
        await fixture.finishCancelled(session)
    }

    /// vm.json changed on disk after the app loaded it (another tool saved it): the app reads the library
    /// once and installs what is saved. Before, the loaded entry no longer matched the file and the CLI's
    /// digest, and the install was refused with `configurationChanged`.
    func testInstallUsesTheCurrentSavedConfigurationAfterVMJsonChangedOnDisk() async throws {
        let fixture = HvfWindowsInstallStoreFixture(), config = fixture.config()
        defer { fixture.clean() }
        try fixture.save(config)
        let library = fixture.library()
        var saved = config
        saved.displayWidth = 1440
        try fixture.save(saved)
        XCTAssertEqual(library.vms.first { $0.slug == config.slug }, config, "the app still holds the old entry")

        let accepted = try library.requestOwnedInstall(vmID: config.slug, .install)
        XCTAssertEqual(accepted.disposition, .accepted)
        let observedSession = await waitForSession(fixture, library: library, slug: config.slug)
        let session = try XCTUnwrap(observedSession)
        XCTAssertEqual(library.windowsInstallSessions.record(for: config.slug)?.sourceConfig, saved)
        XCTAssertEqual(try library.requestOwnedInstall(vmID: config.slug, .installCancel).disposition, .cancelAccepted)
        await fixture.finishCancelled(session)
    }

    /// An install started in the window: install-status and install-cancel answered `targetUnavailable`,
    /// and `install` failed as busy, after which install-status reported that failure while Windows
    /// went on installing.
    func testTheCLIFollowsAndCancelsAnInstallStartedInTheWindow() async throws {
        let fixture = HvfWindowsInstallStoreFixture(), config = fixture.config()
        defer { fixture.clean() }
        try fixture.save(config)
        let library = fixture.library()
        let session = library.windowsInstallSession(for: config)
        let started = try XCTUnwrap(session.start())
        await started.value

        let status = try library.requestOwnedInstall(vmID: config.slug, .installStatus)
        XCTAssertEqual(status.disposition, .status)
        XCTAssertEqual(status.observation?.phase, .preparingSource)
        let install = try library.requestOwnedInstall(vmID: config.slug, .install)
        XCTAssertEqual(install.disposition, .existing)
        XCTAssertEqual(install.observation?.operationID, status.observation?.operationID)
        XCTAssertEqual(fixture.made, 1)
        let cancel = try library.requestOwnedInstall(vmID: config.slug, .installCancel)
        XCTAssertEqual(cancel.disposition, .cancelAccepted)
        XCTAssertEqual(try library.requestOwnedInstall(vmID: config.slug, .installStatus).observation?.phase, .cancelling)
        await fixture.finishCancelled(session)
        XCTAssertEqual(try library.requestOwnedInstall(vmID: config.slug, .installStatus).observation?.phase, .cancelled)
    }
}
