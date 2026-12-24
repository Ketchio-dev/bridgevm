import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class NativeCLISetNetworkTests: XCTestCase {
    func testNetworkChoiceIsRequiredAndExclusive() throws {
        let args = ["--json", "set-network", "개발-vm", "--network", "off"]
        XCTAssertEqual(try NativeCLIOptions.parse(arguments: args).command, .setNetwork("개발-vm", enabled: false))
        XCTAssertTrue(try NativeCLIOptions.parse(arguments: ["set-network", "--help"]).showHelp)
        for bad in [["set-network", "vm"], ["set-network", "vm", "--network", "true"],
                    ["settings", "vm", "--network", "on"], args + ["--network", "on"], args + ["--cpus", "1"],
                    ["set-resources", "vm", "--cpus", "1", "--memory-mib", "2048", "--network", "off"]] {
            XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: bad))
        }
    }

    func testOwnerTogglesOnlyNetworkingAndRebindsTheStoppedSession() async throws {
        let f = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { f.clean() }
        var saved = f.config("개발-vm")
        saved.memMiB = 5120; saved.cpuCount = 1; saved.clipboardSyncEnabled = false
        f.save(saved)
        let root = f.root, id = saved.slug, file = f.registration(saved)
        let paths = HvfMediaLeaseSession.finalMediaPaths(saved)
        for path in [paths.disk, paths.vars] {
            let url = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: url)
        }
        func command(_ enabled: Bool) async -> NativeCLISetPreference {
            await Task.detached { NativeCLISetPreference.run(rootURL: root, id: id, networkEnabled: enabled) }.value
        }
        let before = try Data(contentsOf: file)
        let unavailable = await command(false)
        XCTAssertEqual(unavailable.exitStatus, 1)
        XCTAssertEqual(unavailable.changed, false)
        let library = try NativeRuntimeLibraryHandle.open(rootURL: root, create: false)
        let owner = try NativeRuntimeOwner(library: library)
        defer { owner.close() }
        let model = f.library(probe: probe), instance = UUID().uuidString
        let handlers = NativeRuntimeAppRequestHandlers(appInstanceID: instance, library: library.identity,
            validateOwner: { try owner.validateCurrentOwnership() }, retainedModel: { model })
        try handlers.serve(owner: owner) { request in
            try await NativeRuntimeAppObservation.response(request, library: library.identity,
                appInstanceID: instance, retainedModel: model)
        }
        let session = try XCTUnwrap(model.hvfRuntimeDetailSession(for: saved))
        // A network RPC can never set CPUs or memory, even if a client sends both payloads.
        let mixed = NativeRuntimeSettingsRequest(schema: .network, requestID: UUID().uuidString,
            library: library.identity, appInstanceID: instance, vmID: id,
            savedDigest: try NativeRuntimeConfigurationIdentity.digest(config: saved),
            cpuCount: 1, memoryMiB: 2048, networkEnabled: false, durableDiskWritesEnabled: nil, startWithBridgeVM: nil, guestResolution: nil, commandKeyMode: nil,
            retinaEnabled: nil, hardwareCursorEnabled: nil)
        XCTAssertThrowsError(try model.setPreference(mixed, context: .init(deadline: NativeRuntimeTransport.now + 1),
                                                     validateOwner: owner.validateCurrentOwnership)) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .invalidMessage)
        }
        // A legacy VM with no network key is already on. Even this no-op requires a stopped VM.
        probe.running = true
        let external = await command(true)
        XCTAssertEqual(external.unavailableReason, "busy")
        probe.running = false
        let same = await command(true)
        XCTAssertTrue(same.complete, same.text)
        XCTAssertEqual(same.changed, false)
        XCTAssertEqual(try Data(contentsOf: file), before)
        let off = await command(false)
        XCTAssertEqual(off.exitStatus, 0, off.text)
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(off)) as? NSDictionary
        XCTAssertEqual(json, ["schema": "bridgevm.app-set-network.v1", "scope": "saved-configuration",
                              "vmID": id, "networkEnabled": false, "complete": true, "changed": true] as NSDictionary)
        saved.networkEnabled = false
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: root, id: id), saved)
        XCTAssertEqual(model.latestConfiguration(for: saved), saved)
        XCTAssertTrue(model.hvfRuntimeDetailSession(for: saved) === session)
        XCTAssertFalse(session.config.virtioNet)
        let committed = try Data(contentsOf: file)
        session.connectionState = .booting
        let busy = await command(true)
        XCTAssertEqual(busy.unavailableReason, "busy")
        session.connectionState = .stopped
        let state = HvfSuspend.stateURL(bundlePath: saved.bundlePath)
        try Data([1]).write(to: state)
        let suspended = await command(true)
        XCTAssertEqual(suspended.unavailableReason, "suspended")
        try FileManager.default.removeItem(at: state)
        XCTAssertEqual(try Data(contentsOf: file), committed)
        let on = await command(true)
        XCTAssertTrue(on.complete, on.text)
        XCTAssertEqual(on.changed, true)
        XCTAssertTrue(session.config.virtioNet)
        XCTAssertEqual(try NativeCLISettings(rootURL: root, id: id).networkEnabled, true)
    }
}
