import AppKit
import Foundation
import XCTest
@testable import BridgeVMControl

/// Quit waits for each agreed shutdown or save before answering AppKit.
@MainActor
final class ControlAppTerminationTests: XCTestCase {
    @MainActor final class FakeSession: ControlAppTerminationSession {
        var blocksAppTermination: Bool
        var terminationName: String?
        var stops = 0, forces = 0
        var canSuspendForQuit = true, isSuspended = false
        var isInstallation = false, isSuspending = false
        var discardsChangesAtShutdown = false
        init(running: Bool, name: String? = nil) { blocksAppTermination = running; terminationName = name }
        func requestTerminationStop() { stops += 1 }
        func requestTerminationSuspend() -> Bool { isSuspending = true; return true }
        func requestTerminationForceStop() { forces += 1 }
        func pollTerminationWait() {}
    }

    @MainActor final class Harness {
        var sessions: [FakeSession] = []
        var confirmations: [Int] = [], confirmAnswer = ControlAppTermination.QuitChoice.shutDown
        var deadlines: [Bool] = [], deadlineAnswers: [ControlAppTermination.DeadlineChoice] = []
        var deadlineAlerts: [NSAlert] = []
        var replies: [Bool] = []
        var shown: [[ObjectIdentifier]] = []
        var clock: TimeInterval = 100
        var savingFiles = false
        lazy var termination = ControlAppTermination(
            sessions: { [unowned self] in self.sessions },
            presenter: .init(
                confirmQuit: { [unowned self] prompt in self.confirmations.append(prompt.running); return self.confirmAnswer },
                decideAtDeadline: { [unowned self] afterForce, running, _ in
                    self.deadlines.append(afterForce)
                    self.deadlineAlerts.append(ControlAppTermination.Presenter.shutdownDelayAlert(afterForce: afterForce, running: running))
                    return self.deadlineAnswers.removeFirst()
                },
                showShuttingDown: { [unowned self] in self.shown.append($0.map(ObjectIdentifier.init)) }),
            reply: { [unowned self] in self.replies.append($0) }, now: { [unowned self] in self.clock },
            savingFiles: { [unowned self] in self.savingFiles })
    }

    func testRunningSessionsTerminateLaterWithOneStopEachAndReplyAfterTeardown() {
        let h = Harness()
        let first = FakeSession(running: true), second = FakeSession(running: true), idle = FakeSession(running: false)
        h.sessions = [first, idle, second]

        XCTAssertEqual(h.termination.shouldTerminate(reason: .user), .terminateLater)
        XCTAssertEqual(h.confirmations, [2], "One alert for every running VM")
        XCTAssertEqual([first.stops, second.stops, idle.stops], [1, 1, 0])
        first.blocksAppTermination = false
        h.termination.poll()
        XCTAssertEqual(h.replies, [], "The owner lock stays until every stop completes")
        second.blocksAppTermination = false
        h.termination.poll()
        XCTAssertEqual(h.replies, [true])
        h.termination.poll()
        XCTAssertEqual(h.replies, [true], "AppKit gets one answer")
    }

    /// A VM running in the background (its window closed) gets its window back while Windows shuts
    /// down, so a Windows app asking to save is seen instead of a quit that just waits a minute.
    func testQuitShowsTheWindowOfEachVMWindowsIsShuttingDownIn() {
        let h = Harness()
        let first = FakeSession(running: true), install = FakeSession(running: true), idle = FakeSession(running: false)
        install.isInstallation = true
        h.sessions = [first, idle, install]
        XCTAssertEqual(h.termination.shouldTerminate(reason: .user), .terminateLater)
        XCTAssertEqual(h.shown, [[ObjectIdentifier(first)]], "Not the idle VM, nor an installation being cancelled")

        let cancelled = Harness()
        cancelled.sessions = [FakeSession(running: true)]
        cancelled.confirmAnswer = .cancel
        XCTAssertEqual(cancelled.termination.shouldTerminate(reason: .user), .terminateCancel)
        XCTAssertEqual(cancelled.shown, [])
    }

    func testNoRunningSessionTerminatesNowWithoutAlert() {
        let h = Harness()
        h.sessions = [FakeSession(running: false)]
        XCTAssertEqual(h.termination.shouldTerminate(reason: .user), .terminateNow)
        XCTAssertEqual(h.termination.shouldTerminate(reason: .logoutRestartOrShutdown), .terminateNow)
        XCTAssertEqual(h.confirmations, [])
        XCTAssertEqual(h.sessions[0].stops, 0)
    }

    func testLogoutRestartOrShutdownStopsWithoutAlert() {
        let h = Harness()
        let running = FakeSession(running: true)
        h.sessions = [running]
        XCTAssertEqual(h.termination.shouldTerminate(reason: .logoutRestartOrShutdown), .terminateLater)
        XCTAssertEqual(h.confirmations, [])
        XCTAssertEqual(running.stops, 1)
    }

    func testCancelledAlertLeavesTheVMRunning() {
        let h = Harness()
        let running = FakeSession(running: true)
        h.sessions = [running]
        h.confirmAnswer = .cancel
        XCTAssertEqual(h.termination.shouldTerminate(reason: .user), .terminateCancel)
        XCTAssertEqual(running.stops, 0)
    }

    func testShutdownDelayDefaultsToKeepWaitingBeforeAndAfterAForceStop() {
        for afterForce in [false, true] {
            let alert = ControlAppTermination.Presenter.shutdownDelayAlert(afterForce: afterForce)
            alert.layout()
            XCTAssertEqual(alert.buttons.map(\.title), ["Keep Waiting", afterForce ? "Quit Anyway" : "Force Stop and Quit", "Cancel Quit"])
            XCTAssertEqual(alert.buttons[0].keyEquivalent, "\r")
            XCTAssertTrue(alert.buttons[1].hasDestructiveAction)
            XCTAssertEqual(alert.buttons[2].keyEquivalent, "\u{1b}")
        }
    }

    /// With two VMs running, the deadline question says which one Windows is still shutting down in.
    func testDeadlineAlertNamesTheVMsStillShuttingDown() {
        let h = Harness()
        let work = FakeSession(running: true, name: "Work"), games = FakeSession(running: true, name: "Games")
        let install = FakeSession(running: true)
        h.sessions = [work, games, install]
        XCTAssertEqual(h.termination.shouldTerminate(reason: .logoutRestartOrShutdown), .terminateLater)
        work.blocksAppTermination = false
        h.deadlineAnswers = [.keepWaiting]
        h.clock += ControlAppTermination.deadline; h.termination.poll()
        XCTAssertEqual(h.deadlineAlerts.first?.messageText, "“Games” is still shutting down.")

        typealias P = ControlAppTermination.Presenter
        let dev = FakeSession(running: true, name: "Dev")
        XCTAssertEqual(P.shutdownDelayAlert(afterForce: false, running: [work, games, dev]).messageText,
                       "“Work”, “Games” and “Dev” are still shutting down.")
        XCTAssertEqual(P.shutdownDelayAlert(afterForce: true, running: [games]).messageText, "“Games” is still stopping.")
        XCTAssertEqual(P.shutdownDelayAlert(afterForce: true, running: [work, games]).messageText,
                       "“Work” and “Games” are still stopping.")
        XCTAssertEqual(P.shutdownDelayAlert(afterForce: false).messageText, "The VM is still shutting down.")
    }

    /// Linux VMs quit through the same question.
    func testTheQuitQuestionNamesNoGuestSystem() {
        for running in [1, 3] {
            let alert = ControlAppTermination.Presenter.quitAlert(.init(running: running))
            XCTAssertFalse((alert.messageText + alert.informativeText).contains("Windows"))
        }
    }

    func testQuitButtonsKeepCancelAndShutdownDistinctWithAndWithoutSuspend() {
        for canSuspend in [false, true] {
            let prompt = ControlAppTermination.QuitPrompt(running: 1, discardsChanges: true, canSuspend: canSuspend)
            let buttons = ControlAppTermination.Presenter.quitAlert(prompt).buttons
            XCTAssertEqual(buttons.last?.keyEquivalent, "\u{1b}")
            XCTAssertTrue(buttons[canSuspend ? 1 : 0].hasDestructiveAction)
            XCTAssertEqual(prompt.choice(for: .alertFirstButtonReturn), canSuspend ? .suspend : .shutDown)
            XCTAssertEqual(prompt.choice(for: .alertSecondButtonReturn), canSuspend ? .shutDown : .cancel)
            XCTAssertEqual(prompt.choice(for: .alertThirdButtonReturn), .cancel)
            XCTAssertEqual(prompt.choice(for: .abort), .cancel)
        }
    }

    func testUserQuitWarnsOnlyForRunningVMsThatDiscardChanges() {
        let ordinary = FakeSession(running: true), rollback = FakeSession(running: true)
        rollback.discardsChangesAtShutdown = true
        let install = FakeSession(running: true)
        install.isInstallation = true
        var sessions = [ordinary, rollback]
        var questions: [String] = []
        let termination = ControlAppTermination(sessions: { sessions }, presenter: .init(confirmQuit: { prompt in
            questions.append(ControlAppTermination.Presenter.quitAlert(prompt).informativeText)
            return .cancel
        }, decideAtDeadline: { _, _, _ in .keepWaiting }), reply: { _ in XCTFail() })
        XCTAssertEqual(termination.shouldTerminate(reason: .user), .terminateCancel)
        sessions.append(install)
        XCTAssertEqual(termination.shouldTerminate(reason: .user), .terminateCancel)
        rollback.blocksAppTermination = false
        XCTAssertEqual(termination.shouldTerminate(reason: .user), .terminateCancel)
        XCTAssertEqual(questions.map { $0.contains("including saved files") }, [true, true, false])
        XCTAssertTrue(questions[1].contains("already being saved"))
        XCTAssertTrue(questions[1].contains("2 running VMs"))
        XCTAssertTrue(sessions.allSatisfy { $0.stops == 0 })
    }

    func testLogoutDeadlinesWarnOnlyWhileTheDiscardingVMStillBlocksQuit() {
        let h = Harness()
        let rollback = FakeSession(running: true)
        rollback.discardsChangesAtShutdown = true
        h.sessions = [rollback, FakeSession(running: true, name: "Work")]
        h.deadlineAnswers = [.forceStop, .keepWaiting, .cancelQuit]
        XCTAssertEqual(h.termination.shouldTerminate(reason: .logoutRestartOrShutdown), .terminateLater)
        XCTAssertTrue(h.confirmations.isEmpty)
        h.clock += ControlAppTermination.deadline; h.termination.poll()
        h.clock += ControlAppTermination.deadline; h.termination.poll()
        rollback.blocksAppTermination = false
        h.clock += ControlAppTermination.deadline; h.termination.poll()
        XCTAssertEqual(h.deadlines, [false, true, true])
        XCTAssertEqual(h.deadlineAlerts.map { $0.informativeText.contains("including saved files") }, [true, true, false])
    }

    func testDeadlineOffersForceStopThenQuitAnyway() {
        let h = Harness()
        let running = FakeSession(running: true)
        h.sessions = [running]
        XCTAssertEqual(h.termination.shouldTerminate(reason: .logoutRestartOrShutdown), .terminateLater)
        h.clock += ControlAppTermination.deadline - 1; h.termination.poll()
        XCTAssertEqual(h.deadlines, [])
        h.deadlineAnswers = [.keepWaiting, .forceStop, .quitAnyway]
        h.clock += 1; h.termination.poll()
        XCTAssertEqual(h.deadlines, [false])
        XCTAssertEqual(running.forces, 0)
        h.clock += ControlAppTermination.deadline; h.termination.poll()
        XCTAssertEqual(h.deadlines, [false, false])
        XCTAssertEqual(running.forces, 1)
        XCTAssertEqual(h.replies, [])
        h.clock += ControlAppTermination.deadline; h.termination.poll()
        XCTAssertEqual(h.deadlines, [false, false, true], "After a Force Stop the user may quit anyway")
        XCTAssertEqual(h.replies, [true])
    }

    func testCancelAtTheDeadlineKeepsTheAppAndAllowsALaterQuit() {
        let h = Harness()
        let running = FakeSession(running: true)
        h.sessions = [running]
        XCTAssertEqual(h.termination.shouldTerminate(reason: .user), .terminateLater)
        h.deadlineAnswers = [.cancelQuit]
        h.clock += ControlAppTermination.deadline; h.termination.poll()
        XCTAssertEqual(h.replies, [false])
        XCTAssertEqual(h.termination.shouldTerminate(reason: .user), .terminateLater)
        XCTAssertEqual(h.confirmations, [1, 1])
    }

    func testQuitOffersToKeepOpenAppsOnAnOwnedVMThatCanSuspend() throws {
        let f = try HvfOwnedRuntimeControllerTests.Fixture(inputFile: true); defer { f.clean() }
        let store = try HvfRuntimeSessionStoreFixture(); defer { store.clean() }
        let session = f.base.session()
        session.config.libraryContext = .init(config: store.config(), rootURL: store.root)
        f.bind(session)
        f.controller.receive(.ready)
        session.beginOwnedInputBoot()
        XCTAssertTrue(session.suspendAvailable)
        var buttons: [String] = [], replies: [Bool] = []
        let termination = ControlAppTermination(sessions: { [session] }, presenter: .init(
            confirmQuit: { prompt in
                buttons = ControlAppTermination.Presenter.quitAlert(prompt).buttons.map(\.title)
                return prompt.canSuspend ? .suspend : .cancel
            }, decideAtDeadline: { _, _, _ in XCTFail("offered Force Stop"); return .keepWaiting }),
            reply: { replies.append($0) })
        session.guestToolsDriveAttached = true
        XCTAssertEqual(termination.shouldTerminate(reason: .user), .terminateCancel)
        XCTAssertFalse(buttons.contains("Suspend and Quit"))
        session.guestToolsDriveAttached = false
        XCTAssertEqual(termination.shouldTerminate(reason: .user), .terminateLater)
        XCTAssertEqual(buttons, ["Suspend and Quit", "Shut Down and Quit", "Cancel"])
        let input = URL(fileURLWithPath: session.config.evidenceDir).appendingPathComponent("input.ctl")
        XCTAssertEqual(try String(contentsOf: input, encoding: .utf8), "SUSPEND\n")
        session.suspendReported("BVSUSPEND failed: No space left on device")
        termination.poll()
        XCTAssertEqual(replies, [false])
        XCTAssertEqual(session.pause, .running)
        XCTAssertTrue(try XCTUnwrap(session.pauseNotice).contains("full"))
        XCTAssertNil(f.controller.operation)
    }

    /// The first VM was already being saved, and ended, when the second one's file copy cancelled the quit.
    func testSuspendAndQuitSavesNoVMUntilEveryCopyWarningWasGiven() throws {
        let fixtures = try (0..<2).map { _ in try HvfOwnedRuntimeControllerTests.Fixture(inputFile: true) }
        let store = try HvfRuntimeSessionStoreFixture()
        defer { fixtures.forEach { $0.clean() }; store.clean() }
        let sessions = fixtures.map { f in
            let session = f.base.session()
            session.config.libraryContext = .init(config: store.config(), rootURL: store.root)
            f.bind(session)
            f.controller.receive(.ready)
            session.beginOwnedInputBoot()
            return session
        }
        func inputs() throws -> [String] {
            try sessions.map { try String(contentsOfFile: $0.config.evidenceDir + "/input.ctl", encoding: .utf8) }
        }
        let idle = sessions[0], copying = sessions[1]
        let job = copying.fileDrops.begin(in: fixtures[1].base.root.appendingPathComponent("drops"))
        copying.fileDrops.staged(job.id, .init(files: 1, bytes: 6), sent: true)
        var shown: [ObjectIdentifier] = []
        let quit = ControlAppTermination(sessions: { sessions }, presenter: .init(
            confirmQuit: { _ in .suspend },
            decideAtDeadline: { _, _, _ in XCTFail("nothing is shutting down"); return .keepWaiting },
            showShuttingDown: { shown += $0.map { ObjectIdentifier($0) } }), reply: { _ in XCTFail("nothing was saved yet") })

        XCTAssertEqual(quit.shouldTerminate(reason: .user), .terminateCancel)
        XCTAssertEqual(try inputs(), ["", ""])
        XCTAssertEqual([idle.pause, copying.pause], [.running, .running])
        XCTAssertNil(idle.pauseNotice)
        XCTAssertEqual(copying.pauseNotice?.contains("still being copied"), true)
        XCTAssertEqual(shown, [ObjectIdentifier(copying)], "its window says why")

        XCTAssertEqual(quit.shouldTerminate(reason: .user), .terminateLater, "asked again")
        XCTAssertEqual(try inputs(), ["SUSPEND\n", "SUSPEND\n"])
    }

    func testSuspendAndQuitWaitsForEveryVMAndNeverShutsDownALateArrival() {
        for newRun in [false, true] {
            let h = Harness(), first = FakeSession(running: true), second = FakeSession(running: true)
            h.sessions = [first, second]
            h.confirmAnswer = .suspend
            XCTAssertEqual(h.termination.shouldTerminate(reason: .user), .terminateLater)
            XCTAssertTrue(first.isSuspending && second.isSuspending)
            XCTAssertEqual(h.shown, [])
            first.blocksAppTermination = false; first.isSuspended = true
            h.clock += 2 * ControlAppTermination.deadline
            h.termination.poll()
            XCTAssertEqual(h.replies, [])
            if newRun { h.sessions.append(FakeSession(running: true)) }
            second.blocksAppTermination = false; second.isSuspended = true
            h.termination.poll()
            XCTAssertEqual(h.replies, [!newRun])
            XCTAssertTrue(h.sessions.allSatisfy { $0.stops == 0 && $0.forces == 0 })
        }
    }

    func testAnExitWithoutSavedMemoryCannotCompleteSuspendAndQuit() {
        let h = Harness(), vm = FakeSession(running: true)
        h.sessions = [vm]
        h.confirmAnswer = .suspend
        XCTAssertEqual(h.termination.shouldTerminate(reason: .user), .terminateLater)
        vm.blocksAppTermination = false
        h.termination.poll()
        XCTAssertEqual(h.replies, [false])
        XCTAssertEqual(vm.stops, 0)
    }

    func testQuitDoesNotShutDownAVMThatStartedAfterTheQuestion() {
        let work = FakeSession(running: true), temporary = FakeSession(running: true)
        temporary.discardsChangesAtShutdown = true
        for startDuringDialog in [true, false] {
            var sessions = [work], replies: [Bool] = []
            let quit = ControlAppTermination(sessions: { sessions }, presenter: .init(
                confirmQuit: { prompt in
                    XCTAssertFalse(prompt.discardsChanges)
                    if startDuringDialog { sessions.append(temporary) }
                    return .shutDown
                }, decideAtDeadline: { _, _, _ in XCTFail(); return .cancelQuit }), reply: { replies.append($0) })
            if startDuringDialog {
                XCTAssertEqual(quit.shouldTerminate(reason: .user), .terminateCancel)
                XCTAssertEqual(work.stops, 0)
            } else {
                XCTAssertEqual(quit.shouldTerminate(reason: .user), .terminateLater)
                sessions.append(temporary)
                quit.poll()
                XCTAssertEqual(replies, [false])
            }
            XCTAssertEqual(temporary.stops, 0)
        }
    }

    func testSuspendAndQuitRechecksAllVMsBeforeSavingAny() {
        let work = FakeSession(running: true), games = FakeSession(running: true)
        let quit = ControlAppTermination(sessions: { [work, games] }, presenter: .init(
            confirmQuit: { prompt in
                XCTAssertTrue(prompt.canSuspend)
                games.canSuspendForQuit = false
                return .suspend
            }, decideAtDeadline: { _, _, _ in XCTFail(); return .cancelQuit }), reply: { _ in XCTFail() })
        XCTAssertEqual(quit.shouldTerminate(reason: .user), .terminateCancel)
        XCTAssertFalse(work.isSuspending || games.isSuspending)
        XCTAssertEqual(work.stops + games.stops, 0)
    }

    func testQuitWaitsForASuspendWithoutAskingOrStoppingIt() {
        for reason in [ControlAppTermination.QuitReason.user, .logoutRestartOrShutdown] {
            let h = Harness(), saving = FakeSession(running: true)
            saving.isSuspending = true
            h.sessions = [saving]
            XCTAssertEqual(h.termination.shouldTerminate(reason: reason), .terminateLater)
            h.deadlineAnswers = [.keepWaiting]
            h.clock += ControlAppTermination.deadline * 3; h.termination.poll()
            XCTAssertEqual(h.confirmations, [])
            XCTAssertEqual(h.deadlines, [], "A slow save is not offered Force Stop")
            XCTAssertEqual(h.replies, [])
            saving.blocksAppTermination = false; saving.isSuspending = false
            h.termination.poll()
            XCTAssertEqual(h.replies, [true])
            XCTAssertEqual([saving.stops, saving.forces], [0, 0])
        }
    }

    func testAFailedOrStuckSuspendCancelsTheQuitAndLeavesTheVMAlone() {
        for stuck in [false, true] {
            let h = Harness(), saving = FakeSession(running: true)
            saving.isSuspending = true
            h.sessions = [saving]
            h.deadlineAnswers = [.keepWaiting, .keepWaiting]
            XCTAssertEqual(h.termination.shouldTerminate(reason: .user), .terminateLater)
            h.clock += ControlAppTermination.suspendLimit - 1; h.termination.poll()
            XCTAssertEqual(h.replies, [])
            if stuck { h.clock += 1 } else { saving.isSuspending = false }
            h.termination.poll()
            XCTAssertEqual(h.replies, [false])
            XCTAssertEqual([saving.stops, saving.forces], [0, 0])
            XCTAssertEqual(h.deadlines, [])
            guard !stuck else { continue }
            XCTAssertEqual(h.termination.shouldTerminate(reason: .user), .terminateLater)
            XCTAssertEqual(h.confirmations, [1], "The next quit asks about it like any running VM")
            XCTAssertEqual(saving.stops, 1)
        }
    }

    /// A file copied out of Windows is being saved on the Mac. Its original is still in Windows and a cut copy
    /// never gets its name, so a stuck one lets the quit go on.
    func testQuitWaitsForAFileBeingSavedWithoutAskingButNotForever() {
        for reason in [ControlAppTermination.QuitReason.user, .logoutRestartOrShutdown] {
            for stuck in [false, true] {
                let h = Harness()
                h.savingFiles = true
                XCTAssertEqual(h.termination.shouldTerminate(reason: reason), .terminateLater)
                h.termination.poll()
                h.clock += ControlAppTermination.suspendLimit - 1; h.termination.poll()
                XCTAssertEqual(h.replies, [])
                if stuck { h.clock += 1 } else { h.savingFiles = false }
                h.termination.poll()
                XCTAssertEqual(h.replies, [true])
                XCTAssertEqual(h.confirmations, [])
                XCTAssertEqual(h.deadlines, [])
            }
        }
    }

    func testAFileStillBeingSavedAfterTheVMStoppedGetsItsOwnTime() {
        for forced in [false, true] {
            let h = Harness(), work = FakeSession(running: true)
            h.sessions = [work]
            h.savingFiles = true
            XCTAssertEqual(h.termination.shouldTerminate(reason: .user), .terminateLater)
            h.deadlineAnswers = [forced ? .quitAnyway : .keepWaiting]
            h.clock += ControlAppTermination.suspendLimit; h.termination.poll()
            work.blocksAppTermination = forced
            h.termination.poll()
            XCTAssertEqual(h.replies, [])
            h.savingFiles = false
            h.termination.poll()
            XCTAssertEqual(h.replies, [true])
            XCTAssertEqual(h.deadlines, [false])
        }
    }

    func testOnlyTheOrdinaryVMIsAskedAboutAndStoppedWhileAnotherSuspends() {
        let h = Harness()
        let saving = FakeSession(running: true, name: "Saving"), work = FakeSession(running: true, name: "Work")
        saving.isSuspending = true
        h.sessions = [saving, work]
        XCTAssertEqual(h.termination.shouldTerminate(reason: .user), .terminateLater)
        XCTAssertEqual(h.confirmations, [1])
        XCTAssertEqual(h.shown, [[ObjectIdentifier(work)]])
        h.deadlineAnswers = [.forceStop, .quitAnyway]
        h.clock += ControlAppTermination.deadline; h.termination.poll()
        XCTAssertEqual(h.deadlineAlerts.first?.messageText, "“Work” is still shutting down.")
        XCTAssertEqual(work.forces, 1)
        h.clock += ControlAppTermination.deadline; h.termination.poll()
        XCTAssertEqual(h.replies, [], "Quit Anyway for one VM must not cut the other's save short")
        saving.blocksAppTermination = false
        h.termination.poll()
        XCTAssertEqual(h.replies, [true])
        XCTAssertEqual([saving.stops, saving.forces], [0, 0])
    }

    /// The user agreed to shut this VM down; a suspend that starts and fails meanwhile changes nothing.
    func testAFailedSuspendKeepsAnAgreedShutdownGoing() {
        let h = Harness(), work = FakeSession(running: true)
        h.sessions = [work]
        XCTAssertEqual(h.termination.shouldTerminate(reason: .user), .terminateLater)
        work.isSuspending = true
        h.termination.poll()
        XCTAssertEqual(work.stops, 1, "Not asked again while it is saved")
        work.isSuspending = false
        h.termination.poll()
        XCTAssertEqual(work.stops, 2)
        XCTAssertEqual(h.replies, [])
        work.blocksAppTermination = false
        h.termination.poll()
        XCTAssertEqual(h.replies, [true])
    }

    /// Real sessions: a request nothing answers ends by the session's own timeout, and a save that
    /// finishes stays `isSuspending` until its teardown, so it never looks like a failed one.
    func testARealSuspendResolvesTheQuitWhenUnansweredAndWhenSaved() async throws {
        for answered in [false, true] {
            let f = try HvfOwnedRuntimeControllerTests.Fixture(inputFile: true); defer { f.clean() }
            let session = HvfEngineSession(config: f.base.config, repoRoot: f.base.root,
                processIsRunning: { _ in false }, vtpmKeyProvider: f.base.keys)
            f.bind(session)
            f.controller.receive(.ready)
            var now: TimeInterval = 100, replies: [Bool] = []
            session.ownedStartNow = { now }
            session.pause = .suspending; session.suspendSentAt = now // as requestSuspend leaves them
            let termination = ControlAppTermination(sessions: { [session] }, presenter: .init(
                confirmQuit: { _ in XCTFail("asked to shut down"); return .shutDown },
                decideAtDeadline: { _, _, _ in XCTFail("offered Force Stop"); return .keepWaiting }),
                reply: { replies.append($0) }, now: { now })
            XCTAssertEqual(termination.shouldTerminate(reason: .user), .terminateLater)
            if answered { session.suspendReported("BVSUSPEND saving") }
            now += HvfEngineSession.pauseAnswerTimeout
            session.pollTerminationWait(); termination.poll()
            XCTAssertEqual(replies, answered ? [] : [false])
            if answered {
                now += ControlAppTermination.deadline * 2
                session.pollTerminationWait(); termination.poll()
                XCTAssertEqual(replies, [], "A save under way has no session timeout")
                f.controller.receive(.complete(failure: nil))
                termination.poll()
                XCTAssertEqual(replies, [], "The runner has not exited yet")
                try await f.exit()
                termination.poll()
                XCTAssertEqual(replies, [true])
            }
            XCTAssertNil(f.controller.operation, "No stop was requested")
        }
    }

    func testQuitReasonComesFromTheQuitAppleEvent() {
        func quit(_ reason: OSType?, asParameter: Bool = false) -> NSAppleEventDescriptor {
            let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass),
                eventID: AEEventID(kAEQuitApplication), targetDescriptor: nil,
                returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
            if let reason, asParameter {
                event.setParam(NSAppleEventDescriptor(enumCode: reason), forKeyword: AEKeyword(kAEQuitReason))
            } else if let reason {
                event.setAttribute(NSAppleEventDescriptor(typeCode: reason), forKeyword: AEKeyword(kAEQuitReason))
            }
            return event
        }
        XCTAssertEqual(ControlAppTermination.QuitReason.current(nil), .user, "Cmd+Q sends no Apple Event")
        XCTAssertEqual(ControlAppTermination.QuitReason.current(quit(nil)), .user, "The Dock's Quit has no reason")
        for reason in [kAEReallyLogOut, kAERestart, kAEShutDown] {
            XCTAssertEqual(ControlAppTermination.QuitReason.current(quit(OSType(reason))), .logoutRestartOrShutdown)
            XCTAssertEqual(ControlAppTermination.QuitReason.current(quit(OSType(reason), asParameter: true)),
                           .logoutRestartOrShutdown)
        }
    }
}
