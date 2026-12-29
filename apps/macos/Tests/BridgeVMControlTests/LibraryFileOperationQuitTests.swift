import XCTest
@testable import BridgeVMControl

/// Quitting during a Move, Duplicate or Delete waits for it. A quit used to exit at once and cut a
/// move's copy short, leaving the VM hidden behind its unfinished-move record at the next launch.
@MainActor
final class LibraryFileOperationQuitTests: XCTestCase {
    func testQuitDuringAMoveWaitsForTheMoveThenQuits() async throws {
        let f = try LibraryMoveSelectionFixture()
        try f.admit()
        var confirmations = 0, retries = 0
        let termination = ControlAppTermination(sessions: { f.library.appTerminationSessions() },
            presenter: .init(confirmQuit: { _ in XCTFail("No VM is running"); return .cancel },
                decideAtDeadline: { _, _, _ in .cancelQuit },
                confirmAfterPreparation: { confirmations += 1; return true }),
            reply: { _ in XCTFail("Unexpected modal quit") }, preparationLibrary: { f.library },
            retryQuit: { retries += 1 })

        XCTAssertEqual(termination.shouldTerminate(reason: .user), .terminateCancel)
        XCTAssertEqual(confirmations, 1)
        XCTAssertEqual(f.library.quitAfterVMPreparation?.confirmed, true)

        try await f.finish()
        try f.assertMoved()
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(retries, 1, "the quit goes ahead once the move is done")
        XCTAssertNil(f.library.quitAfterVMPreparation)
        XCTAssertEqual(termination.shouldTerminate(reason: .user), .terminateNow)
    }

    /// A logout, restart or shutdown can't wait for a copy and isn't asked about: it is refused so the copy
    /// isn't cut. It used to be refused without a word, so the Mac just didn't restart.
    func testARestartDuringAMoveIsRefusedAndSaysWhy() async throws {
        let f = try LibraryMoveSelectionFixture()
        try f.admit()
        var reveals = 0
        let termination = ControlAppTermination(sessions: { f.library.appTerminationSessions() },
            presenter: .init(confirmQuit: { _ in XCTFail("A system quit asks nothing"); return .cancel },
                decideAtDeadline: { _, _, _ in .cancelQuit },
                confirmAfterPreparation: { XCTFail("A system quit asks nothing"); return false },
                revealLibrary: { reveals += 1 }),
            reply: { _ in XCTFail("Unexpected modal quit") }, preparationLibrary: { f.library })

        XCTAssertEqual(termination.shouldTerminate(reason: .logoutRestartOrShutdown), .terminateCancel)
        XCTAssertEqual(f.library.operationError?.contains("BridgeVM is still preparing VM files"), true,
                       "one sentence says why the Mac didn't log out")
        XCTAssertEqual(reveals, 1, "the library shows the copy that held it")
        XCTAssertNil(f.library.quitAfterVMPreparation, "nothing quits by itself later")
        try await f.finish()
        try f.assertMoved()
    }
}
