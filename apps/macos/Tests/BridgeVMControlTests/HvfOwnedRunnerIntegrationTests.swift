import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfOwnedRuntimeRunnerIntegrationTests: XCTestCase {
    func testOrdinaryTypedAppStopReceivesActualRunnerCleanupAndExit() async throws {
        let fixture = try HvfOwnedRunnerFixture()
        do {
            let identity = try await fixture.start()
            try await fixture.awaitChildren()
            let unrelatedControl = fixture.base.root.appendingPathComponent("unrelated-control")
            try Data("leave unchanged\n".utf8).write(to: unrelatedControl)
            fixture.session.config.ctlFilePath = unrelatedControl.path
            let operationID = UUID()
            guard case let .accepted(operation) = fixture.session.requestOwnedStop(target: identity, operationID: operationID) else {
                throw CocoaError(.executableRuntimeMismatch)
            }
            guard case let .existing(repeated) = fixture.session.requestOwnedStop(target: identity, operationID: operationID) else {
                throw CocoaError(.executableRuntimeMismatch)
            }
            XCTAssertTrue(operation === repeated)
            try await fixture.waitForStop(operation)
            XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.base.root.appendingPathComponent("guest-command-observed").path))
            XCTAssertEqual(try String(contentsOf: unrelatedControl, encoding: .utf8), "leave unchanged\n")
            XCTAssertEqual(fixture.base.launches, 1)
            await fixture.clean()
        } catch { await fixture.clean(); throw error }
    }
}
