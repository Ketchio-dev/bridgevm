import AppKit
import XCTest
@testable import BridgeVMControl

@MainActor
final class ControlDisplayCloseTests: XCTestCase {
    /// A running VM this app started, with Pause available unless `pausable` is false.
    private func running(startedHere: Bool = true, pausable: Bool = true) -> HvfEngineSession {
        let session = HvfEngineSession(config: HvfEngineView.defaultConfig())
        if pausable { session.beginOwnedInputBoot() }
        session.connectionState = .booting
        if startedHere { session.ownedProcessIdentity = HvfOwnedRuntimeIdentity(token: UUID(), processID: 1) }
        return session
    }
    private func plan(_ session: HvfEngineSession, quitting: Bool = false, _ remembered: ControlDisplayCloseChoice?) -> ControlDisplayClosePlan {
        ControlDisplayClosePlan.make(session: session, quitting: quitting, remembered: remembered)
    }
    func testStoppedQuittingPausedAndStoppingCloseWithoutAQuestion() {
        XCTAssertEqual(plan(HvfEngineSession(config: HvfEngineView.defaultConfig()), nil), .close)
        XCTAssertEqual(plan(running(), quitting: true, .shutdown), .close)
        // Paused: Windows stays paused, so neither "Keep running" nor a remembered Pause makes sense.
        for pause in [HvfPauseState.paused, .pausing(sentAt: 0)] {
            let session = running(); session.pause = pause
            for remembered in [nil, ControlDisplayCloseChoice.background, .pause, .shutdown] {
                XCTAssertEqual(plan(session, remembered), .close, "\(pause) \(String(describing: remembered))")
            }
        }
        let stopping = running(); stopping.connectionState = .stopping
        XCTAssertEqual(plan(stopping, .shutdown), .close, "a second close after Shut down closes the window")
    }
    func testRunningAsksOnceOrUsesRememberedChoiceWhenAvailable() {
        XCTAssertEqual(plan(running(), nil), .ask([.background, .pause, .shutdown, .cancel]))
        for choice in [ControlDisplayCloseChoice.background, .pause, .shutdown] {
            XCTAssertEqual(plan(running(), choice), .apply(choice))
        }
        XCTAssertEqual(plan(running(pausable: false), .pause), .ask([.background, .shutdown, .cancel]))
    }
    func testRememberedShutdownDoesNotSilentlyDiscardSavedFiles() {
        let session = running()
        session.config.rollback = true
        XCTAssertEqual(plan(session, .shutdown), .ask([.background, .pause, .shutdown, .cancel]))
        XCTAssertEqual(plan(session, .pause), .apply(.pause))
        XCTAssertEqual(plan(session, .background), .apply(.background))
        XCTAssertEqual(plan(session, quitting: true, .shutdown), .close)
        let alert = ControlDisplayClose.alert(choices: [.background, .suspend, .shutdown, .cancel], discardChanges: true)
        XCTAssertTrue(alert.informativeText.contains("including saved files"))
        XCTAssertTrue(alert.informativeText.contains("Suspend"))
        XCTAssertTrue(alert.suppressionButton?.title.contains("except Shut Down") == true)
    }
    /// A remembered Shut down the app cannot do (Stop refuses) asks instead of refusing every close.
    func testShutDownIsOfferedOnlyWhenStopCanStopTheVM() {
        XCTAssertEqual(plan(running(startedHere: false), .shutdown), .ask([.background, .pause, .cancel]))
        let starting = HvfEngineSession(config: HvfEngineView.defaultConfig())
        starting.guiStartOperation = HvfGUIStartOperation(configuration: starting.config)
        XCTAssertEqual(plan(starting, .shutdown), .ask([.background, .cancel]))
    }
    /// Shut down keeps the window open, so Windows' own screen stays visible while it closes apps, and
    /// shows no "Stop requested." sheet over it.
    func testShutDownKeepsTheWindowOpenWithoutASheet() throws {
        let f = try HvfOwnedRuntimeControllerTests.Fixture(); defer { f.clean() }
        let session = HvfEngineSession(config: f.base.config, repoRoot: f.base.root,
            processIsRunning: { _ in false }, vtpmKeyProvider: f.base.keys)
        session.process = f.process
        session.ownedProcessIdentity = f.controller.identity
        session.ownedController = f.controller
        session.ownedStartNow = { f.clock.value }
        let token = f.controller.identity.token
        f.controller.onChange = { [weak session] in session?.ownedRuntimeChanged(token: token) }
        try FileManager.default.createDirectory(atPath: f.base.config.evidenceDir, withIntermediateDirectories: true)
        f.controller.receive(.ready)
        session.connectionState = .booting
        XCTAssertEqual(plan(session, .shutdown), .apply(.shutdown))

        XCTAssertEqual(ControlDisplayClose.apply(.shutdown, session: session, report: { XCTFail("No sheet: \($0)") }), .shutdownRequested)
        XCTAssertEqual(session.connectionState, .stopping)
    }
    /// The close question can stay open while Windows shuts itself down or the dashboard's Stop runs. The answer
    /// then only closes the window, as a new close would: Pause refused “Only a running VM can be paused.” and
    /// Shut Down “Couldn’t find a running VM…”, and the window stayed open.
    func testAnAnswerGivenAfterWindowsStoppedClosesWithoutARefusal() {
        let session = running()
        guard case let .ask(choices) = plan(session, nil) else { return XCTFail("expected a question") }
        XCTAssertTrue(choices.contains(.pause))
        session.connectionState = .stopping
        for choice in [ControlDisplayCloseChoice.background, .pause, .shutdown] {
            XCTAssertEqual(ControlDisplayClose.apply(choice, session: session, report: { XCTFail("stopping \(choice): \($0)") }), .close)
        }
        session.connectionState = .stopped
        session.ownedProcessIdentity = nil
        XCTAssertEqual(plan(session, nil), .close)
        for choice in [ControlDisplayCloseChoice.background, .pause, .shutdown] {
            XCTAssertEqual(ControlDisplayClose.apply(choice, session: session, report: { XCTFail("stopped \(choice): \($0)") }), .close)
        }
        XCTAssertEqual(ControlDisplayClose.apply(.cancel, session: session, report: { XCTFail("cancel: \($0)") }), .notApplied)
    }
    /// Closing the window twice must not count as the repeated Suspend that cuts a copy to Windows short, and a copy
    /// that never ends must not keep the window open.
    func testRememberedSuspendAsksWhileFilesAreCopied() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("close-copy-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent("input.ctl"))
        let vm = VMConfig(name: "work", displayName: "work", backendKind: "hvf-engine", bundlePath: root.path,
            runnerPath: "", launchSpecPath: "", handoffPath: "", sshKeyPath: "", sshUser: "", leasesPath: "",
            guestName: "work", displayWidth: 1280, displayHeight: 800)
        var config = HvfEngineConfig(targetDiskPath: root.appendingPathComponent("disk").path,
            uefiVarsPath: root.appendingPathComponent("vars").path, evidenceDir: root.path,
            watchdogMs: nil, ramMiB: 6144, smpCpus: 4, clipboardSync: false, shareHostDir: nil, shareGuestDir: nil,
            virtioNet: true, virtioGpu3d: false, nvmeBufferedIO: true,
            ctlFilePath: root.appendingPathComponent("hvf.ctl").path)
        config.libraryContext = HvfLibraryLaunchContext(config: vm, rootURL: root)
        let session = HvfEngineSession(config: config, repoRoot: root) { _ in false }
        defer { session.closeLiveInput() }
        session.ownedProcessIdentity = HvfOwnedRuntimeIdentity(token: UUID(), processID: 1)
        session.connectionState = .connected(host: "Windows")
        session.beginOwnedInputBoot()
        let job = session.fileDrops.begin(in: root.appendingPathComponent("drops"))
        session.fileDrops.staged(job.id, .init(files: 1, bytes: 6), sent: true)

        let asks = ControlDisplayClosePlan.ask([.background, .pause, .suspend, .shutdown, .cancel])
        XCTAssertEqual(plan(session, .suspend), asks)
        XCTAssertEqual(plan(session, .background), .apply(.background))
        var message: String?
        XCTAssertEqual(ControlDisplayClose.apply(.suspend, session: session, report: { message = $0 }), .notApplied)
        XCTAssertEqual(message?.contains("suspend again to stop it"), true)
        XCTAssertEqual(session.pause, .running)
        XCTAssertEqual(plan(session, .suspend), asks, "closing again is not choosing Suspend again")

        session.handle(.unknown("BVAGENT DROP done \(job.id) files=1 bytes=6"))
        XCTAssertEqual(plan(session, .suspend), .apply(.suspend))
        XCTAssertEqual(ControlDisplayClose.apply(.suspend, session: session, report: { XCTFail("copied: \($0)") }), .close)
        XCTAssertEqual(session.pause, .suspending)
    }
    func testAlertHasOnlyAvailableActionsAndRememberCheckbox() {
        let alert = ControlDisplayClose.alert(choices: [.background, .shutdown, .cancel])
        XCTAssertEqual(alert.buttons.map(\.title), ["Keep Running in the Background", "Shut Down", "Cancel"])
        XCTAssertEqual(alert.buttons.last?.keyEquivalent, "\u{1b}")
        XCTAssertEqual(alert.suppressionButton?.title, "Remember my choice")
    }
    func testCancelChangesNothingAndRememberedShutdownCanBeReset() throws {
        let suite = "start-close-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        ControlDisplayClose.remember(.shutdown, defaults: defaults)
        XCTAssertEqual(ControlDisplayClose.remembered(defaults: defaults), .shutdown)
        ControlDisplayClose.remember(nil, defaults: defaults)
        XCTAssertNil(ControlDisplayClose.remembered(defaults: defaults))
        let session = HvfEngineSession(config: HvfEngineView.defaultConfig())
        XCTAssertEqual(ControlDisplayClose.apply(.cancel, session: session, report: { _ in XCTFail("Cancel has no effects") }), .notApplied)
        XCTAssertEqual(session.connectionState, .stopped)
    }
    func testShutdownRefusalKeepsWindowOpenAndReportsOrdinaryStopMessage() {
        let session = HvfEngineSession(config: HvfEngineView.defaultConfig())
        session.attachedToExistingProcess = true
        session.connectionState = .connected(host: "guest") // a VM another app started, still running
        var message: String?
        XCTAssertEqual(ControlDisplayClose.apply(.shutdown, session: session, report: { message = $0 }), .notApplied)
        XCTAssertEqual(message, "Stop the VM from the app or tool that started it.")
    }
}
