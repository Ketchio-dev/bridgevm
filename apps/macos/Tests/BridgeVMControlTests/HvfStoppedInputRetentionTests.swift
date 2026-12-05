import Foundation
import XCTest
@testable import BridgeVMControl

/// The input files carry what the user typed (a Windows password at the sign-in screen goes to the VMM
/// keyboard as `KEY text-hex:`, Guest Tools typing as base64 `TEXTINPUT`). They stayed in the VM's
/// bundle after it stopped, cleared only at its next start, and went along into a duplicate's logs.
@MainActor
final class HvfStoppedInputRetentionTests: XCTestCase {
    func testAFinishedRunLeavesNoTypedTextInTheBundle() async throws {
        let f = try HvfOwnedRuntimeControllerTests.Fixture(); defer { f.clean() }
        let evidence = URL(fileURLWithPath: f.base.config.evidenceDir, isDirectory: true)
        try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
        let input = evidence.appendingPathComponent("input.ctl"), control = URL(fileURLWithPath: f.base.config.ctlFilePath)
        try Data("KEY text-hex:68756e74657232\n".utf8).write(to: input)
        try Data("TEXTINPUT 7 aHVudGVyMg==\n".utf8).write(to: control)
        let session = HvfEngineSession(config: f.base.config, repoRoot: f.base.root) { _ in false }
        let token = f.controller.identity.token
        session.ownedController = f.controller
        f.controller.receive(.message(try f.event("ready", sequence: 1)))
        f.controller.receive(.message(try f.event("complete-not-admitted", sequence: 2, success: true)))
        try await f.exit()
        f.controller.receive(.eof)
        XCTAssertTrue(f.controller.teardownConfirmed)
        session.ownedRuntimeChanged(token: token)
        XCTAssertEqual(try Data(contentsOf: input), Data(), "typed text stayed in logs/hvf/input.ctl")
        XCTAssertEqual(try Data(contentsOf: control), Data(), "typed text stayed in metadata/hvf.ctl")
    }
}
