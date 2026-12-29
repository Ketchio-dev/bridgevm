import AppKit
import XCTest
@testable import BridgeVMControl

@MainActor
final class FirstRunImportQuitTests: XCTestCase {
    func testAcceptedQuitWaitsForImportToPublish() async throws {
        try await checkQuit()
    }

    func testCancelingQuitStillPublishesTheImport() async throws {
        try await checkQuit(cancel: true)
    }

    func testFailedImportCancelsQuitAndKeepsErrorVisible() async throws {
        try await checkQuit(fail: true)
    }

    func testCreateFinishingInsideQuitPromptRetriesAfterAcceptance() async throws {
        let fixture = try FirstRunImportTransactionFixture()
        defer { fixture.remove() }
        let library = LibraryModel(rootURL: fixture.library, migrateLegacy: false)
        library.preparingNewVM = true
        var retries = 0
        let termination = ControlAppTermination(sessions: { [] },
            presenter: .init(confirmQuit: { _ in .cancel }, decideAtDeadline: { _, _, _ in .cancelQuit },
                confirmAfterPreparation: {
                    XCTAssertEqual(library.quitAfterVMPreparation?.confirmed, false)
                    library.preparingNewVM = false
                    library.finishVMPreparation(succeeded: true)
                    return true
                }), reply: { _ in XCTFail("Unexpected modal quit") }, preparationLibrary: { library },
            retryQuit: { retries += 1 })

        XCTAssertEqual(termination.shouldTerminate(reason: .user), .terminateCancel)
        XCTAssertNil(library.quitAfterVMPreparation)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(retries, 1)
    }

    /// AppKit waits inside the retried quit when a file is still being saved, and saving ends on the main queue.
    func testTheRetriedQuitLeavesTheMainQueueRunning() async throws {
        let library = LibraryModel(rootURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), migrateLegacy: false)
        library.preparingNewVM = true
        _ = NSApplication.shared // makes the modal mode, where AppKit waits, a common one
        let retried = expectation(description: "retried")
        var drained = false, drainedWhileWaiting = false
        let termination = ControlAppTermination(sessions: { [] },
            presenter: .init(confirmQuit: { _ in .cancel }, decideAtDeadline: { _, _, _ in .cancelQuit },
                confirmAfterPreparation: {
                    library.preparingNewVM = false
                    library.finishVMPreparation(succeeded: true)
                    return true
                }), reply: { _ in }, preparationLibrary: { library },
            retryQuit: {
                DispatchQueue.main.async { drained = true }
                let keepsRunning = Timer(timeInterval: 0.01, repeats: true) { _ in }
                RunLoop.main.add(keepsRunning, forMode: .modalPanel)
                let deadline = Date().addingTimeInterval(1)
                while !drained, Date() < deadline { _ = RunLoop.main.run(mode: .modalPanel, before: Date().addingTimeInterval(0.02)) }
                drainedWhileWaiting = drained
                keepsRunning.invalidate()
                retried.fulfill()
            })
        XCTAssertEqual(termination.shouldTerminate(reason: .user), .terminateCancel)
        await fulfillment(of: [retried], timeout: 5)
        XCTAssertTrue(drainedWhileWaiting)
    }

    private func checkQuit(cancel: Bool = false, fail: Bool = false) async throws {
        let fixture = try FirstRunImportTransactionFixture()
        defer { fixture.remove() }
        let library = LibraryModel(rootURL: fixture.library, migrateLegacy: false)
        let reachedPublication = DispatchSemaphore(value: 0)
        let allowPublication = DispatchSemaphore(value: 0)
        var confirmations = 0, reveals = 0, quitRequests = 0
        let termination = ControlAppTermination(sessions: { library.appTerminationSessions() },
            presenter: .init(confirmQuit: { _ in XCTFail("Unexpected VM stop prompt"); return .cancel },
                decideAtDeadline: { _, _, _ in .cancelQuit }, confirmAfterPreparation: { confirmations += 1; return true },
                revealLibrary: { reveals += 1 }), reply: { _ in XCTFail("Quit must leave the main run loop available") },
            preparationLibrary: { library }, retryQuit: { quitRequests += 1 })

        let operation = Task {
            await library.importExistingHvfVM(fixture.inputs(), snapshotHelper: HvfMediaImportTestSupport.helper,
                worker: { inputs, root, helper, progress in
                    FirstRunImportWorker.run(inputs, libraryRoot: root, snapshotHelper: helper, progress: progress) { config, root in
                        reachedPublication.signal()
                        guard allowPublication.wait(timeout: .now() + 15) == .success, !fail else {
                            return .notPublished(CocoaError(.fileWriteUnknown))
                        }
                        return VMLibrary.createOutcome(config, rootURL: root)
                    }
                })
        }
        let reached = await waitOffCooperativePool(reachedPublication, seconds: 10)
        XCTAssertTrue(reached)
        XCTAssertEqual(termination.shouldTerminate(reason: .user), .terminateCancel)
        XCTAssertNotNil(library.quitAfterVMPreparation)
        XCTAssertEqual(library.selectedID, LibraryModel.firstRunImportSelectionID)
        XCTAssertEqual(confirmations, 1)
        XCTAssertEqual(reveals, 1)
        XCTAssertEqual(quitRequests, 0)
        if cancel { library.quitAfterVMPreparation = nil }

        allowPublication.signal()
        let error = await operation.value
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }

        XCTAssertNil(library.quitAfterVMPreparation)
        XCTAssertEqual(quitRequests, cancel || fail ? 0 : 1)
        if fail {
            XCTAssertNotNil(error)
            XCTAssertEqual(library.firstRunImportError, error)
            XCTAssertEqual(library.selectedID, LibraryModel.firstRunImportSelectionID)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.entry.path))
            try fixture.assertSources()
        } else {
            XCTAssertNil(error)
            XCTAssertEqual(library.selectedID, "imported")
            try fixture.assertPersisted()
        }
    }
}
