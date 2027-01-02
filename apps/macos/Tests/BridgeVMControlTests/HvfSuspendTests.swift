import XCTest
@testable import BridgeVMControl

/// Suspend as the app drives it: input.ctl `SUSPEND`, the probe's `BVSUSPEND` lines and the saved state's file.
@MainActor
final class HvfSuspendTests: XCTestCase {
    private func suspendedVM() throws -> (HvfRuntimeSessionStoreFixture, LibraryModel, VMConfig, HvfEngineSession, URL) {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        let saved = fixture.config(); fixture.save(saved)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let state = HvfSuspend.stateURL(bundlePath: saved.bundlePath)
        try FileManager.default.createDirectory(at: state.deletingLastPathComponent(), withIntermediateDirectories: true)
        XCTAssertFalse(session.isSuspended)
        try Data("state".utf8).write(to: state)
        return (fixture, library, saved, session, state)
    }

    func testARunningVMTakesSuspendWithHeldKeysReleasedAndRunsOnWhenItFails() throws {
        let (fixture, _, _, session, state) = try suspendedVM(); defer { fixture.clean() }
        try FileManager.default.removeItem(at: state)
        XCTAssertFalse(session.suspendAvailable)
        XCTAssertNotNil(session.requestSuspend().message)
        let evidence = URL(fileURLWithPath: session.config.evidenceDir)
        try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
        let input = evidence.appendingPathComponent("input.ctl")
        try Data().write(to: input)
        session.connectionState = .booting
        session.beginOwnedInputBoot()
        XCTAssertTrue(session.suspendAvailable)

        XCTAssertEqual(session.requestSuspend(), .requested)
        XCTAssertTrue(try String(contentsOf: input, encoding: .utf8).hasSuffix("SUSPEND\n"))
        XCTAssertTrue(session.pause.holdsInput)
        XCTAssertFalse(session.suspendAvailable, "one request is enough")
        let menu = HvfVirtualMachineMenuState(session: session)
        XCTAssertFalse(menu.pauses || menu.restarts || menu.stops, "the VM ends by itself once it is saved")
        XCTAssertNotNil(session.requestResume().message)
        XCTAssertEqual(LibraryDashboardRuntimeState(session: session, observedRunning: true), .suspending)

        session.suspendReported("BVSUSPEND failed: the Guest Tools drive is attached; restart Windows first")
        XCTAssertEqual(session.pause, .running)
        XCTAssertTrue(try XCTUnwrap(session.pauseNotice).contains("shut down Windows"))
        XCTAssertTrue(HvfLiveSnapshot.failedText("the Guest Tools drive is attached").contains("shut down Windows"))

        session.config.rollback = true
        session.suspendReported("BVSUSPEND failed: the Guest Tools drive is attached; restart Windows first")
        let warning = try XCTUnwrap(session.pauseNotice)
        XCTAssertTrue(warning.contains("Pause"))
        XCTAssertTrue(warning.contains("outside the VM"))
        XCTAssertTrue(warning.contains("turn off Discard changes at shutdown"))
        session.config.rollback = false

        // A request the VM never answers gives the input back; one it is working on waits.
        var now: TimeInterval = 100
        session.ownedStartNow = { now }
        XCTAssertEqual(session.requestSuspend(), .requested)
        session.suspendReported("BVSUSPEND saving")
        XCTAssertNil(session.suspendMemoryPercent)
        session.handle(.unknown("BVSUSPEND memory=65"))
        session.handle(.unknown("BVSUSPEND memory=60"))
        XCTAssertEqual(session.suspendMemoryPercent, 65)
        session.handle(.unknown("BVSUSPEND memory=100"))
        XCTAssertEqual(session.suspendLabel, "Finishing the save…")
        now += 60
        session.expireUnansweredPause()
        XCTAssertEqual(session.pause, .suspending)
        session.suspendReported("BVSUSPEND failed: x")
        XCTAssertEqual(session.requestSuspend(), .requested)
        XCTAssertNil(session.suspendMemoryPercent)
        now += 5
        session.expireUnansweredPause()
        XCTAssertEqual(session.pause, .running)

        session.unreservedSnapshotOperations = 1
        XCTAssertFalse(session.suspendAvailable, "a snapshot of the running VM is being made")
    }

    func testSuspendDoesNotInterruptAFullDrivePauseOrAnAttachedToolsDrive() throws {
        let (fixture, _, _, session, state) = try suspendedVM(); defer { fixture.clean() }
        try FileManager.default.removeItem(at: state)
        let evidence = URL(fileURLWithPath: session.config.evidenceDir)
        try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
        let input = evidence.appendingPathComponent("input.ctl")
        try Data().write(to: input)
        session.connectionState = .connected(host: "Windows")
        session.beginOwnedInputBoot()

        session.storageReported("BVSTORAGE full errno=28 free=0 path=/Volumes/Work")
        session.pauseReported("BVPAUSE paused")
        XCTAssertFalse(session.suspendAvailable)
        XCTAssertTrue(try XCTUnwrap(session.requestSuspend().message).contains("Work"))
        XCTAssertEqual(session.pause, .paused)
        session.pauseReported("BVPAUSE resumed")
        XCTAssertTrue(session.suspendAvailable)

        session.guestToolsDriveAttached = true
        XCTAssertFalse(session.suspendAvailable)
        XCTAssertTrue(try XCTUnwrap(session.requestSuspend().message).contains("Guest Tools"))
        XCTAssertEqual(try Data(contentsOf: input), Data())
        XCTAssertEqual(session.pause, .running)
    }

    /// A running library VM with its input channel, and a file to drop on it.
    private func runningVM(agent: Bool) throws -> (HvfRuntimeSessionStoreFixture, HvfEngineSession, input: URL, file: URL) {
        let (fixture, _, _, session, state) = try suspendedVM()
        try FileManager.default.removeItem(at: state)
        let evidence = URL(fileURLWithPath: session.config.evidenceDir)
        try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
        let input = evidence.appendingPathComponent("input.ctl")
        try Data().write(to: input)
        session.connectionState = agent ? .connected(host: "Windows") : .booting
        session.beginOwnedInputBoot()
        session.serviceStarted = agent
        let file = fixture.root.appendingPathComponent("report.txt")
        try Data("report".utf8).write(to: file)
        return (fixture, session, input, file)
    }

    /// Suspend ended the VM process in the middle of a folder's copy: part of it stayed on the Windows desktop, and
    /// the stop cleared the copy's notice. A copy Windows never answers must not keep the VM from being suspended.
    func testSuspendWarnsOnceAboutACopyAndGoesAheadWhenRepeated() async throws {
        let (fixture, session, input, file) = try runningVM(agent: true); defer { fixture.clean() }
        session.pauseReported("BVPAUSE paused")
        await session.copyDroppedFiles([file])?.value
        XCTAssertEqual(session.requestSuspend().message, "Files are still being copied to Windows. Resume the VM and wait for the copy "
            + "to finish, or suspend again to stop it, which can leave missing or incomplete files in Windows.")
        XCTAssertEqual(session.pause, .paused)
        session.pauseReported("BVPAUSE resumed")

        await session.copyDroppedFiles([file])?.value
        XCTAssertEqual(session.requestSuspend().message, "Files are still being copied to Windows. Wait for the copy "
            + "to finish, or suspend again to stop it, which can leave missing or incomplete files in Windows.")
        XCTAssertEqual(session.pause, .running)
        XCTAssertTrue(session.suspendAvailable)
        XCTAssertFalse(try String(contentsOf: input, encoding: .utf8).contains("SUSPEND"))
        XCTAssertEqual(session.requestSuspend(), .requested, "no answer from Windows since")
        XCTAssertTrue(try String(contentsOf: input, encoding: .utf8).hasSuffix("SUSPEND\n"))

        session.suspendReported("BVSUSPEND failed: x")
        XCTAssertTrue(session.fileDrops.hasPendingCopies, "the copy goes on with Windows")
        XCTAssertEqual(session.requestSuspend(), .requested, "a retry after a failed save needs no second warning")
    }

    /// Guest Tools may never start, so these files must not keep the VM from being suspended.
    func testFilesWaitingForWindowsAreKeptWhenTheSuspendFails() async throws {
        let (fixture, session, _, file) = try runningVM(agent: false); defer { fixture.clean() }
        await session.copyDroppedFiles([file])?.value
        XCTAssertTrue(try XCTUnwrap(session.requestSuspend().message).contains("suspend again to continue without copying them"))
        XCTAssertEqual(session.requestSuspend(), .requested)
        session.suspendReported("BVSUSPEND failed: x")
        XCTAssertEqual(session.fileDrops.waitingForWindows().count, 1)
    }

    /// Suspend and Quit keeps the app and the VM running and says why, instead of offering only Shut Down.
    func testSuspendAndQuitWarnsAboutACopyAndStaysOpenUntilAskedAgain() throws {
        let f = try HvfOwnedRuntimeControllerTests.Fixture(inputFile: true); defer { f.clean() }
        let vm = VMConfig(name: "work", displayName: "work", backendKind: "hvf-engine", bundlePath: f.base.root.path,
            runnerPath: "", launchSpecPath: "", handoffPath: "", sshKeyPath: "", sshUser: "", leasesPath: "",
            guestName: "work", displayWidth: 1280, displayHeight: 800)
        var config = f.base.config
        config.libraryContext = HvfLibraryLaunchContext(config: vm, rootURL: f.base.root)
        let session = HvfEngineSession(config: config, repoRoot: f.base.root,
            processIsRunning: { _ in false }, vtpmKeyProvider: f.base.keys)
        f.bind(session)
        f.controller.receive(.ready)
        session.beginOwnedInputBoot()
        defer { session.closeLiveInput() }
        let job = session.fileDrops.begin(in: f.base.root.appendingPathComponent("drops"))
        session.fileDrops.staged(job.id, .init(files: 1, bytes: 6), sent: true)

        var revealed = 0
        let termination = ControlAppTermination(sessions: { [session] }, presenter: .init(
            confirmQuit: { prompt in XCTAssertTrue(prompt.canSuspend); return .suspend },
            decideAtDeadline: { _, _, _ in XCTFail("nothing is shutting down"); return .keepWaiting },
            revealLibrary: { revealed += 1 }), reply: { _ in XCTFail("the quit was already cancelled") })
        XCTAssertEqual(termination.shouldTerminate(reason: .user), .terminateCancel)
        XCTAssertEqual(revealed, 1)
        XCTAssertEqual(session.pause, .running)
        XCTAssertTrue(try XCTUnwrap(session.pauseNotice).contains("still being copied"))
        XCTAssertTrue(session.fileDrops.isPending(job.id))

        for _ in 0..<2 { termination.poll() }
        XCTAssertEqual(session.pause, .running, "only the user's next Suspend and Quit repeats it")
        XCTAssertTrue(session.requestTerminationSuspend())
        XCTAssertEqual(session.pause, .suspending)
        XCTAssertNil(session.pauseNotice)
    }

    func testSuspendedVMOffersResumeInsteadOfAColdStartOrSnapshot() throws {
        let (fixture, library, saved, session, state) = try suspendedVM(); defer { fixture.clean() }
        library.selectedID = saved.slug
        XCTAssertEqual(library.selectedPaletteCommands(dismiss: {}).first?.title, "Resume \(saved.name)")
        let card = HvfWindowsSnapshotCard(config: session.config, session: session)
        XCTAssertEqual(card.statusText, HvfSuspend.resumeFirst)
        try FileManager.default.removeItem(at: state)
        let reservation = try XCTUnwrap(session.reserveRuntimeMutation(kind: .snapshot))
        XCTAssertNotNil(session.startupDisplaySpinnerText, "the display was black during restore")
        session.finishRuntimeMutation(reservation)
        XCTAssertNil(session.startupDisplaySpinnerText)
    }

    func testAStoppedVMWaitsForItsSnapshotBeforeItsFilesMove() throws {
        let (fixture, library, saved, session, state) = try suspendedVM(); defer { fixture.clean() }
        try FileManager.default.removeItem(at: state)
        XCTAssertNil(library.libraryActionRefusal(for: saved))
        session.unreservedSnapshotOperations = 1
        XCTAssertEqual(library.libraryActionRefusal(for: saved), HvfEngineSession.snapshotBusy)
    }

    func testASuspendedVMContinuesFromItsFileAndItsDiskWaits() throws {
        let (fixture, library, saved, session, state) = try suspendedVM(); defer { fixture.clean() }
        let args = session.config.runnerArguments(manifestPath: "m", runnerPath: "r", firmwareCodePath: "f", probePath: "p")
        let option = try XCTUnwrap(args.firstIndex(of: "--helper-suspend-state"))
        XCTAssertEqual(args[option + 1], state.path)
        XCTAssertEqual(LibraryDashboardRuntimeState(session: session, observedRunning: false), .suspended)
        XCTAssertNil(library.requestWindowsClone(saved))
        XCTAssertEqual(library.cloneError, HvfSuspend.resumeFirst)
        XCTAssertNil(session.reserveRuntimeMutation(kind: .snapshot))

        // A start that was refused says why, and discarding the saved state lets Windows start fresh.
        session.suspendReported("BVSUSPEND refused: the VM's settings changed since it was suspended")
        let message = try XCTUnwrap(session.runtimeFailureText)
        XCTAssertTrue(message.contains("settings changed"))
        XCTAssertTrue(message.contains("Discard Suspended State, then Start"))
        XCTAssertFalse(message.contains("Change them back"), "Hardware settings are locked while suspended")
        XCTAssertTrue(library.canDiscardSuspendedState(saved))
        XCTAssertNil(library.discardSuspendedState(saved))
        XCTAssertFalse(FileManager.default.fileExists(atPath: state.path))
        XCTAssertNil(session.runtimeFailureText)
        XCTAssertFalse(library.canDiscardSuspendedState(saved))
        XCTAssertNotNil(library.requestWindowsClone(saved))
    }

    func testChangedResourcesAreShownEvenWhenTheHelperExitsBeforePolling() throws {
        let (fixture, _, _, session, state) = try suspendedVM(); defer { fixture.clean() }
        let log = session.config.runLogURL
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        let changed = "BVSUSPEND refused: the VM's settings changed since it was suspended"
        let shape = "BVSUSPEND shape saved: cpus=3 ram=5368709120 battery=false data_disks=0 other devices"
        try Data("\(shape)\nBVSUSPEND shape now:   cpus=4 ram=6442450944 battery=false\n\(changed)\n".utf8).write(to: log)
        session.connectionState = .booting
        session.markStopped()
        let message = try XCTUnwrap(session.runtimeFailureText)
        XCTAssertTrue(message.contains("3 CPUs and 5 GB"), message)
        XCTAssertFalse(message.contains("other devices"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: state.path))

        session.handle(.unknown(changed))
        XCTAssertFalse(try XCTUnwrap(session.runtimeFailureText).contains("3 CPUs"), "Don’t reuse an earlier refusal’s settings")
        session.handle(.unknown(shape))
        session.handle(.unknown(changed))
        XCTAssertTrue(try XCTUnwrap(session.runtimeFailureText).contains("3 CPUs and 5 GB"))
    }

    func testResumeRefusalAtTeardownStillExplainsRecovery() throws {
        let (fixture, _, _, session, _) = try suspendedVM(); defer { fixture.clean() }
        let log = session.config.runLogURL
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("BVSUSPEND refused: a file is missing: /missing.iso\n".utf8).write(to: log)
        session.connectionState = .booting
        session.markStopped()
        XCTAssertTrue(session.runtimeFailureText?.contains("/missing.iso") == true)
    }

    func testReplacedLinuxInstallerCanExplainADiskChangeOnResume() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            session.config.linuxGuest = true
            let changed = "BVSUSPEND refused: the VM's disk changed since it was suspended"
            session.suspendReported(changed)
            XCTAssertFalse(try XCTUnwrap(session.runtimeFailureText).contains("installer ISO"))
            session.config.installerISO = fixture.root.appendingPathComponent("Fedora.iso").path
            session.suspendReported(changed)
            XCTAssertTrue(try XCTUnwrap(session.runtimeFailureText).contains("disk or installer ISO changed"))
            session.suspendReported("BVSUSPEND refused: the VM's UEFI variables changed since it was suspended")
            XCTAssertFalse(try XCTUnwrap(session.runtimeFailureText).contains("installer ISO"))
        }
    }

    func testLinuxResumeExplainsAnInstallerThatWasSkippedButIsNowReadable() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            session.config.linuxGuest = true
            let iso = fixture.root.appendingPathComponent("Windows Projects - Fedora.iso")
            session.config.installerISO = iso.path
            let shape = "cpus=4 ram=6442450944 battery=false data_disks=0 VirtPlatformDeviceConfig { xhci_present: true, hda_present: false, virtio_boot_media_present: "
            let saved = "BVSUSPEND shape saved: \(shape)false, virtio_net_present: false }"
            let now = "BVSUSPEND shape now:   \(shape)true, virtio_net_present: false }"
            let changed = "BVSUSPEND refused: the VM's settings changed since it was suspended"
            try Data("readable placeholder".utf8).write(to: iso)
            session.handle(.unknown(saved))
            session.handle(.unknown(now))
            session.handle(.unknown(changed))
            let message = try XCTUnwrap(session.runtimeFailureText)
            XCTAssertTrue(message.contains("without the installer ISO"), message)
            XCTAssertTrue(message.contains(iso.path))
            XCTAssertTrue(message.contains("rename") && message.contains("Resume"))
            XCTAssertTrue(message.contains("Keep all drives connected"))
            XCTAssertFalse(message.contains("virtio_") || message.contains("Discard"))

            session.handle(.unknown(changed))
            XCTAssertFalse(try XCTUnwrap(session.runtimeFailureText).contains(iso.path), "Only advise renaming for this refusal")
            session.handle(.unknown(saved.replacingOccurrences(of: "media_present: false", with: "media_present: true")))
            session.handle(.unknown(changed))
            XCTAssertFalse(try XCTUnwrap(session.runtimeFailureText).contains(iso.path), "The ISO was already attached")

            let smaller = saved.replacingOccurrences(of: "cpus=4 ram=6442450944", with: "cpus=2 ram=4294967296")
            session.handle(.unknown(smaller))
            session.handle(.unknown(now))
            session.handle(.unknown(changed))
            let combined = try XCTUnwrap(session.runtimeFailureText)
            XCTAssertTrue(combined.contains("2 CPUs and 4 GB") && combined.contains("without the installer ISO"))
            XCTAssertTrue(combined.contains("Hardware settings are locked while suspended"), combined)
            XCTAssertTrue(combined.contains("Renaming the ISO alone won’t let Linux resume"))
            XCTAssertFalse(combined.contains("temporarily rename") || combined.contains("Resume"))

            try FileManager.default.removeItem(at: iso)
            session.config.dataDisks = [fixture.root.appendingPathComponent("missing-data").path]
            session.handle(.unknown(saved))
            session.handle(.unknown(changed))
            let missing = try XCTUnwrap(session.runtimeFailureText)
            XCTAssertTrue(missing.contains("missing-data"))
            XCTAssertFalse(missing.contains(iso.path), "The skipped ISO is not a missing disk")
        }
    }

    func testLinuxResumeKeepsTheExactMissingInstallerPath() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            session.config.linuxGuest = true
            let path = fixture.root.appendingPathComponent("Windows Projects/Fedora.iso").path
            session.config.installerISO = path
            session.handle(.unknown("BVSUSPEND shape saved: cpus=2 ram=4294967296 battery=false"))
            session.handle(.unknown("BVSUSPEND refused: the VM's settings changed since it was suspended"))
            let message = try XCTUnwrap(session.runtimeFailureText)
            XCTAssertTrue(message.hasPrefix("Linux couldn’t continue"))
            XCTAssertTrue(message.contains("Put the missing file back: \(path)"))
            XCTAssertTrue(message.contains("Discard Suspended State, then Start"))
            XCTAssertTrue(message.contains("2 CPUs and 4 GB"))
        }
    }

    /// The ISO deleted while the VM was suspended read as "settings changed", which nobody had.
    func testARefusedResumeNamesTheMissingFile() {
        let changed = "BVSUSPEND refused: the VM's settings changed since it was suspended"
        XCTAssertTrue(HvfSuspend.refusedText(changed, files: ["/dev/null", "/absent/ubuntu.iso"])
            .contains("a file that is missing: /absent/ubuntu.iso. Put that file back, or choose Discard Suspended State"))
        XCTAssertTrue(HvfSuspend.refusedText(changed, files: ["/dev/null"]).contains("settings changed"))
        XCTAssertTrue(HvfSuspend.refusedText("BVSUSPEND refused: damaged suspended memory", linux: true)
            .hasPrefix("Linux couldn’t continue because its saved session is damaged. Restore the whole VM from a backup"))
        XCTAssertTrue(HvfSuspend.refusedText("BVSUSPEND refused: the TPM did not open: TPM state: incomplete file")
            .hasPrefix("Windows couldn’t continue because its TPM didn’t open. Restart your Mac and try again, or choose Discard"))
        XCTAssertTrue(HvfSuspend.refusedText("BVSUSPEND refused: a file the VM uses is missing: /absent/office.iso")
            .contains("missing: /absent/office.iso. Put"))
    }

    /// Each of these made the suspended Windows' next start fail with "the VM's settings changed", and the
    /// display driver's own flag could not even be changed back.
    func testChangesToTheMachineWaitForASuspendedWindows() throws {
        let (fixture, library, saved, session, state) = try suspendedVM(); defer { fixture.clean() }
        let file = fixture.registration(saved), before = try Data(contentsOf: file)
        XCTAssertEqual(session.applyResources(memMiB: 2048, cpus: 1).message, HvfSuspend.resumeFirst)
        XCTAssertEqual(session.applyNetworkToggle(false).message, HvfSuspend.resumeFirst)
        XCTAssertEqual(session.applyGuestResolution("1920x1080").message, HvfSuspend.resumeFirst)
        XCTAssertEqual(session.applyExperimental3DToggle(true).message, HvfSuspend.resumeFirst)
        XCTAssertEqual(session.addDataDisk(gib: 1), HvfSuspend.resumeFirst)
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertNil(HvfDisplayDriverFlag.record(session), "installed before Suspend: waits for the next full stop")
        XCTAssertNil(library.latestConfiguration(for: saved).virtioDisplayDriverInstalled)
        XCTAssertEqual(HvfVMSettingsSheet(session: session).runningNoticeText, HvfSuspend.resumeFirst)
        XCTAssertNil(session.applyClipboardSyncToggle(false).message, "not part of the machine")

        try FileManager.default.removeItem(at: state)
        XCTAssertNil(HvfDisplayDriverFlag.saveIfStopped(session))
        XCTAssertEqual(library.latestConfiguration(for: saved).virtioDisplayDriverInstalled, true)
        XCTAssertNil(session.applyNetworkToggle(false).message)
    }

    /// The driver was installed, Windows suspended and BridgeVM quit: the setting lived in memory only, so
    /// Windows kept its basic display after the next full stop.
    func testAWaitingDisplayDriverOutlivesTheApp() throws {
        let (fixture, library, saved, session, state) = try suspendedVM(); defer { fixture.clean() }
        withExtendedLifetime(library) { XCTAssertNil(HvfDisplayDriverFlag.record(session)) }
        XCTAssertNil(session.pendingDisplayDriver, "nothing is left in memory for the next app to miss")

        let reopened = fixture.library(probe: HvfClipboardSyncProbe())
        let later = try XCTUnwrap(reopened.hvfRuntimeDetailSession(for: reopened.latestConfiguration(for: saved)))
        XCTAssertFalse(later.config.virtioGpu2d, "a suspended Windows resumes on the display it had")
        try FileManager.default.removeItem(at: state) // resumed; now Windows shuts down
        later.connectionState = .connected(host: "guest")
        later.markStopped()
        let latest = reopened.latestConfiguration(for: saved)
        XCTAssertEqual(latest.virtioDisplayDriverInstalled, true)
        XCTAssertNil(latest.waitingDisplayDriver)
        XCTAssertTrue(later.config.virtioGpu2d)
    }

    func testDiscardDoesNotRemoveAFolderInPlaceOfSavedMemory() throws {
        let (fixture, library, saved, _, state) = try suspendedVM(); defer { fixture.clean() }
        let files = FileManager.default
        try files.removeItem(at: state)
        try files.createDirectory(at: state, withIntermediateDirectories: false)
        let note = state.appendingPathComponent("notes.txt")
        try Data("notes".utf8).write(to: note)
        XCTAssertNotNil(library.discardSuspendedState(saved))
        XCTAssertEqual(try Data(contentsOf: note), Data("notes".utf8))
    }

    func testDiscardDoesNotFollowLinkedMetadataIntoAnotherVM() throws {
        let (fixture, library, saved, _, state) = try suspendedVM(); defer { fixture.clean() }
        let files = FileManager.default
        let metadata = state.deletingLastPathComponent()
        let other = metadata.deletingLastPathComponent().appendingPathComponent("other")
        let memory = try Data(contentsOf: state)
        try files.moveItem(at: metadata, to: other)
        try files.createSymbolicLink(at: metadata, withDestinationURL: other)
        XCTAssertNotNil(library.discardSuspendedState(saved))
        XCTAssertEqual(try Data(contentsOf: other.appendingPathComponent("suspend.state")), memory)
    }

    func testDiscardKeepsSavedMemoryWhenTheVMChangedBeforeConfirmation() throws {
        let (fixture, library, saved, _, state) = try suspendedVM(); defer { fixture.clean() }
        XCTAssertTrue(library.canDiscardSuspendedState(saved))
        var replacement = saved
        replacement.displayName = "Another VM"
        fixture.save(replacement)
        try Data("another session".utf8).write(to: state, options: .atomic)
        let temporaryDisk = HvfRollback.directory(bundlePath: saved.bundlePath).appendingPathComponent("disk.raw")
        try FileManager.default.createDirectory(at: temporaryDisk.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("temporary".utf8).write(to: temporaryDisk)
        XCTAssertNotNil(library.discardSuspendedState(saved))
        XCTAssertEqual(try Data(contentsOf: state), Data("another session".utf8))
        XCTAssertEqual(try Data(contentsOf: temporaryDisk), Data("temporary".utf8), "the saved memory still needs it")
        library.reload()
        XCTAssertNil(library.discardSuspendedState(replacement))
        XCTAssertFalse(FileManager.default.fileExists(atPath: state.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporaryDisk.path))
    }

    func testDiscardingTheSuspendedStateAppliesTheWaitingDisplayDriver() throws {
        let (fixture, library, saved, session, _) = try suspendedVM(); defer { fixture.clean() }
        XCTAssertNil(HvfDisplayDriverFlag.record(session))
        XCTAssertNil(library.discardSuspendedState(library.latestConfiguration(for: saved)))
        XCTAssertEqual(library.latestConfiguration(for: saved).virtioDisplayDriverInstalled, true)
    }
}
