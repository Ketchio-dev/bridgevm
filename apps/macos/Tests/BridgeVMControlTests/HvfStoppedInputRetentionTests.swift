import Foundation
import XCTest
@testable import BridgeVMControl

/// The input files carry what the user typed (a Windows password at the sign-in screen goes to the VMM
/// keyboard as `KEY text-hex:`, Guest Tools typing as base64 `TEXTINPUT`). They stayed in the VM's
/// bundle after it stopped, cleared only at its next start, and went along into a duplicate's logs.
@MainActor
final class HvfStoppedInputRetentionTests: XCTestCase {
    func testAFinishedRunLeavesNoTypedTextInTheBundle() async throws {
        let f = try HvfOwnedRuntimeControllerTests.Fixture(inputFile: true); defer { f.clean() }
        let evidence = URL(fileURLWithPath: f.base.config.evidenceDir, isDirectory: true)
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

    /// Only the run's own files: a control file that replaced the launched one, or another path the settings
    /// point at since, belongs to someone else and is left as it is.
    func testOnlyTheFilesTheRunWasLaunchedWithAreEmptied() async throws {
        let f = try HvfOwnedRuntimeControllerTests.Fixture(inputFile: true); defer { f.clean() }
        let input = URL(fileURLWithPath: f.base.config.evidenceDir).appendingPathComponent("input.ctl")
        let control = URL(fileURLWithPath: f.base.config.ctlFilePath)
        let unrelated = f.base.root.appendingPathComponent("unrelated-control")
        try Data("KEY text-hex:68\n".utf8).write(to: input)
        try Data("replacement remains unchanged\n".utf8).write(to: control, options: .atomic)
        try Data("leave unchanged\n".utf8).write(to: unrelated)
        let session = HvfEngineSession(config: f.base.config, repoRoot: f.base.root) { _ in false }
        session.config.ctlFilePath = unrelated.path
        let token = f.controller.identity.token
        session.ownedController = f.controller
        f.controller.receive(.message(try f.event("ready", sequence: 1)))
        f.controller.receive(.message(try f.event("complete-not-admitted", sequence: 2, success: true)))
        try await f.exit()
        f.controller.receive(.eof)
        session.ownedRuntimeChanged(token: token)
        XCTAssertEqual(try Data(contentsOf: input), Data())
        XCTAssertEqual(try String(contentsOf: control, encoding: .utf8), "replacement remains unchanged\n")
        XCTAssertEqual(try String(contentsOf: unrelated, encoding: .utf8), "leave unchanged\n")
    }
}
