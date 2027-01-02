import Foundation
import XCTest
@testable import BridgeVMControl

final class NativeCLIStatusTests: XCTestCase {
    func testStatusOptionsPreserveUnicodeWithoutRequiringRegistration() throws {
        for arguments in [["status", "개발-vm", "--json"], ["--json", "status", "개발-vm"]] {
            let options = try NativeCLIOptions.parse(arguments: arguments)
            XCTAssertEqual(options.command, .status("개발-vm"))
            XCTAssertTrue(options.json)
        }
        XCTAssertTrue(try NativeCLIOptions.parse(arguments: ["status", "--help"]).showHelp)
        for arguments in [["status"], ["status", "../vm"], ["status", "vm", "extra"]] {
            XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: arguments))
        }
    }

    func testAbsentOwnerReturnsStructuredUnobservedWithoutCreatingLibrary() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-status-\(UUID().uuidString)")
        let snapshot = NativeCLIRuntimeStatus.snapshot(rootURL: root, id: "missing")
        XCTAssertFalse(snapshot.complete)
        XCTAssertEqual(snapshot.runtimeState, "unobserved")
        XCTAssertEqual(snapshot.unavailableReason, "ownerUnavailable")
        XCTAssertTrue(snapshot.sessions.isEmpty)
        XCTAssertNil(snapshot.appInstanceID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testMissingAndUnreadableSavedConfigurationDoNotMutateLibrary() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-status-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let handle = try NativeRuntimeLibraryHandle.open(rootURL: root, create: false)
        let missing = NativeCLIRuntimeStatus.snapshot(rootURL: root, id: "missing")
        XCTAssertEqual(missing.savedConfiguration.state, .missing)
        XCTAssertTrue(missing.text.contains("Run `bridgevm app list --library '\(missing.libraryPath)'` to find its ID."), missing.text)
        XCTAssertFalse(missing.text.contains("isn’t running"))
        let entry = root.appendingPathComponent("broken")
        try FileManager.default.createDirectory(at: entry, withIntermediateDirectories: true)
        let bytes = Data("invalid config".utf8), config = entry.appendingPathComponent("vm.json")
        try bytes.write(to: config)
        let saved = NativeCLIStatusConfiguration.read(library: handle, id: "broken")
        XCTAssertEqual(saved.state, .unreadable)
        XCTAssertNil(saved.digest)
        XCTAssertEqual(try Data(contentsOf: config), bytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["broken"])
    }

    @MainActor func testSuspensionIsSavedStateNotThePreviousExit() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        let root = fixture.root
        let exit = NativeRuntimeExitObservation(process: .init(token: NativeRuntimeControlTestSupport.token, processID: 7),
                                                reason: "exit", status: 0)
        let ended = NativeRuntimeSessionObservation(ownership: .ownedExitObserved, connectionState: "stopped",
            acceptedConfigurationDigest: nil, configurationMatch: .unknown, ownedProcess: nil, lastOwnedExit: exit, graphicsMode: nil)
        let running = NativeRuntimeSessionObservation(ownership: .owned, connectionState: "booting",
            acceptedConfigurationDigest: nil, configurationMatch: .unknown, ownedProcess: .init(token: UUID().uuidString, processID: 8),
            lastOwnedExit: exit, graphicsMode: nil)
        func status(_ id: String, _ sessions: [NativeRuntimeSessionObservation]) async throws -> NativeCLIRuntimeStatus {
            let owner = try NativeRuntimeControlTestSupport.owner(root: root) { _, _ in
                NativeRuntimeResponse(appInstanceID: NativeRuntimeControlTestSupport.app, observedAt: 1, sessions: sessions)
            }
            defer { owner.close() }
            return await Task.detached { NativeCLIRuntimeStatus.snapshot(rootURL: root, id: id) }.value
        }
        for linux in [false, true] {
            var vm = fixture.config(linux ? "fedora" : "windows")
            if linux { vm.bootMode = HvfLinuxGuest.bootMode }
            fixture.save(vm)
            let state = HvfSuspend.stateURL(bundlePath: vm.bundlePath)
            let stopped = try await status(vm.slug, [ended])
            XCTAssertTrue(stopped.text.contains("State: Stopped"), stopped.text)
            XCTAssertEqual(stopped.suspendStatePresent, false)
            try Data("saved".utf8).write(to: state)
            let suspended = try await status(vm.slug, [ended])
            XCTAssertTrue(suspended.text.contains("State: Suspended"), suspended.text)
            XCTAssertFalse(suspended.text.contains("State: Stopped"))
            XCTAssertTrue(suspended.text.contains("Start will try to resume the VM."))
            XCTAssertTrue(suspended.text.contains("Last run ended with exit status 0."))
            let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(suspended)) as? NSDictionary
            XCTAssertEqual(json?["suspendStatePresent"] as? Bool, true)
            XCTAssertNil(json?["linux"])
            let reopened = try await status(vm.slug, [])
            XCTAssertTrue(reopened.text.contains("State: Suspended"))
            var starting = ended
            starting.pendingStart = true
            let pending = try await status(vm.slug, [starting])
            XCTAssertTrue(pending.text.contains("State: Preparing to start"))
            XCTAssertNil(pending.suspendStatePresent)
            let resuming = try await status(vm.slug, [running])
            XCTAssertNil(resuming.suspendStatePresent)
            XCTAssertTrue(resuming.text.contains(linux ? "State: Running" : "State: Booting Windows"))
            try FileManager.default.removeItem(at: state)
            let resumed = try await status(vm.slug, [running])
            XCTAssertFalse(resumed.text.contains("State: Suspended"))
            try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false)
            let unknown = try await status(vm.slug, [ended])
            let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(unknown)) as? NSDictionary
            XCTAssertNil(encoded?["suspendStatePresent"])
        }
    }

    /// Text uses the dashboard's state words; PIDs, run tokens, ownership codes and the scope stay in JSON.
    func testStatusTextIsPlainAndJSONKeepsProcessIdentity() throws {
        let token = NativeRuntimeControlTestSupport.token
        let running = NativeRuntimeSessionObservation(ownership: .owned, connectionState: "connected",
            acceptedConfigurationDigest: nil, configurationMatch: .different,
            ownedProcess: .init(token: token, processID: 123),
            lastOwnedExit: .init(process: .init(token: token, processID: 77), reason: "uncaughtSignal", status: 9),
            graphicsMode: .basic3DOff)
        let attached = NativeRuntimeSessionObservation(ownership: .attachedObservation, connectionState: "stopped",
            acceptedConfigurationDigest: nil, configurationMatch: .unknown, ownedProcess: nil, lastOwnedExit: nil,
            graphicsMode: .unverified)
        func status(_ sessions: [NativeRuntimeSessionObservation]) -> NativeCLIRuntimeStatus {
            NativeCLIRuntimeStatus(vmID: "vm", libraryPath: "/l", savedConfiguration: .init(state: .missing, digest: nil),
                complete: true, runtimeState: sessions.isEmpty ? "unobserved" : "observed", unavailableReason: nil,
                appInstanceID: NativeRuntimeControlTestSupport.app, observedAt: 1, sessions: sessions)
        }
        // The app can retain the connection and the old settings during teardown.
        let ended = NativeRuntimeSessionObservation(ownership: .owned, connectionState: "connected",
            acceptedConfigurationDigest: nil, configurationMatch: .different, ownedProcess: running.ownedProcess,
            lastOwnedExit: .init(process: try XCTUnwrap(running.ownedProcess), reason: "exit", status: 0), graphicsMode: nil)
        XCTAssertEqual(ended.cliLines, ["State: Stopped", "  Last run ended with exit status 0."])
        let observed = status([running, attached])
        XCTAssertEqual(observed.text, """
        VM status: vm
        No saved VM has this ID.
        State: Running
          Its saved settings changed after it started. Restart the VM to use them.
          Graphics: standard display, 3D off
          Last run ended by signal 9.
        State: Running
          Started by another app or tool. Stop it there.

        """)
        let json = String(decoding: try JSONEncoder().encode(observed), as: UTF8.self)
        for value in [token, "\"processID\":123", "attached-observation", NativeRuntimeResponse.scope] {
            XCTAssertTrue(json.contains(value), value)
        }
        XCTAssertEqual(status([]).text, "VM status: vm\nNo saved VM has this ID.\nBridgeVM isn’t running this VM.\n")
    }
}
