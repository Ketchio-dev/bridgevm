import AppKit
import Foundation
import XCTest
@testable import BridgeVMControl

/// Quitting stops each running Windows first and answers AppKit only after every teardown.
@MainActor
final class ControlAppTerminationTests: XCTestCase {
    @MainActor final class FakeSession: ControlAppTerminationSession {
        var blocksAppTermination: Bool
        var terminationName: String?
        var stops = 0, forces = 0
        var isInstallation = false
        var discardsChangesAtShutdown = false
        init(running: Bool, name: String? = nil) { blocksAppTermination = running; terminationName = name }
        func requestTerminationStop() { stops += 1 }
        func requestTerminationForceStop() { forces += 1 }
        func pollTerminationWait() {}
    }

    @MainActor final class Harness {
        var sessions: [FakeSession] = []
        var confirmations: [Int] = [], confirmAnswer = true
        var deadlines: [Bool] = [], deadlineAnswers: [ControlAppTermination.DeadlineChoice] = []
        var deadlineAlerts: [NSAlert] = []
        var replies: [Bool] = []
        var shown: [[ObjectIdentifier]] = []
        var clock: TimeInterval = 100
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
            reply: { [unowned self] in self.replies.append($0) }, now: { [unowned self] in self.clock })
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
        cancelled.confirmAnswer = false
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
        h.confirmAnswer = false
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

    func testUserQuitWarnsOnlyForRunningVMsThatDiscardChanges() {
        let ordinary = FakeSession(running: true), rollback = FakeSession(running: true)
        rollback.discardsChangesAtShutdown = true
        let install = FakeSession(running: true)
        install.isInstallation = true
        var sessions = [ordinary, rollback]
        var questions: [String] = []
        let termination = ControlAppTermination(sessions: { sessions }, presenter: .init(confirmQuit: { prompt in
            questions.append(ControlAppTermination.Presenter.quitAlert(prompt).informativeText)
            return false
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
