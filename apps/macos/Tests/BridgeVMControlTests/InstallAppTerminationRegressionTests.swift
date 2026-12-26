import AppKit
import XCTest
@testable import BridgeVMControl

@MainActor
final class InstallAppTerminationRegressionTests: XCTestCase {
    func testQuitIncludesInstallAndWaitsForCancellationCleanupOrCommit() async throws {
        for committing in [false, true] {
            let f = HvfWindowsInstallStoreFixture(); defer { f.clean() }
            let config = f.config(); try f.save(config)
            let library = f.library(), session = library.windowsInstallSession(for: config)
            await (try XCTUnwrap(session.start())).value
            session.commitStarted = committing
            var questions = 0, deadlines = 0, replies: [Bool] = [], clock: TimeInterval = 100
            let termination = ControlAppTermination(sessions: { library.appTerminationSessions() },
                presenter: .init(confirmQuit: { _ in questions += 1; return true },
                    decideAtDeadline: { _, _, _ in deadlines += 1; return .quitAnyway }),
                reply: { replies.append($0) }, now: { clock })
            XCTAssertEqual(termination.shouldTerminate(reason: .user), .terminateLater)
            XCTAssertEqual(questions, 1)
            XCTAssertEqual(session.cancelled, !committing)
            XCTAssertTrue(session.isRunning)
            clock += ControlAppTermination.deadline * 3
            termination.poll()
            XCTAssertEqual(deadlines, committing ? 0 : 1)
            XCTAssertEqual(replies, committing ? [] : [true], "Only publication prevents Quit Anyway")
            if committing { session.finish(.done) }
            else { await f.finishCancelled(session) }
            termination.poll()
            XCTAssertEqual(replies, [true])
        }
    }

    func testInstallationCanBeginSavingWhileTheQuitQuestionIsOpen() async throws {
        let fixture = HvfWindowsInstallStoreFixture()
        defer { fixture.clean() }
        let library = fixture.library()
        let configs = [fixture.config("first"), fixture.config("second")]
        for config in configs { try fixture.save(config) }
        library.reload()
        let sessions = configs.map { library.windowsInstallSession(for: $0) }
        for session in sessions { await (try XCTUnwrap(session.start())).value }
        let termination = ControlAppTermination(sessions: { library.appTerminationSessions() },
            presenter: .init(confirmQuit: { _ in XCTFail(); return false },
                decideAtDeadline: { _, _, _ in .keepWaiting }, confirmWithInstallations: { running, installs in
                    XCTAssertEqual(installs, 2)
                    let alert = ControlAppTermination.Presenter.quitAlert(running: running, installs: installs)
                    sessions[0].commitStarted = true
                    sessions[0].stage = .finalizing
                    XCTAssertFalse(alert.buttons[0].title.contains("Cancel"))
                    XCTAssertTrue(alert.informativeText.contains("already being saved"))
                    XCTAssertTrue(alert.informativeText.contains("start over"))
                    return true
                }), reply: { _ in })
        XCTAssertEqual(termination.shouldTerminate(reason: .user), .terminateLater)
        XCTAssertFalse(sessions[0].cancelled)
        XCTAssertTrue(sessions[1].cancelled)
        let mixed = ControlAppTermination.Presenter.quitAlert(running: 1, installs: 2)
        XCTAssertTrue(mixed.informativeText.contains("running VM will also shut down"))
        sessions[0].finish(.done)
        sessions[1].finish(.cancelled)
        termination.poll()
    }

    func testSystemQuitCancelsInstallWithoutQuestion() async throws {
        let f = HvfWindowsInstallStoreFixture(); defer { f.clean() }
        let config = f.config(); try f.save(config)
        let library = f.library(), session = library.windowsInstallSession(for: config)
        await (try XCTUnwrap(session.start())).value
        var replies: [Bool] = []
        let termination = ControlAppTermination(sessions: { library.appTerminationSessions() },
            presenter: .init(confirmQuit: { _ in XCTFail("System quit must not ask"); return false },
                decideAtDeadline: { _, _, _ in .keepWaiting }), reply: { replies.append($0) })
        XCTAssertEqual(termination.shouldTerminate(reason: .logoutRestartOrShutdown), .terminateLater)
        XCTAssertTrue(session.cancelled)
        XCTAssertEqual(replies, [])
        await f.finishCancelled(session)
        termination.poll()
        XCTAssertEqual(replies, [true])
    }
}
