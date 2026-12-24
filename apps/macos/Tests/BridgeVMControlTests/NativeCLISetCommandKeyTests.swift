import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class NativeCLISetCommandKeyTests: XCTestCase {
    func testCommandKeyRequiresOneMappingForOneVM() throws {
        let verb = "set-command-key", flag = "--command-key"
        XCTAssertTrue(try NativeCLIOptions.parse(arguments: [verb, "--help"]).showHelp)
        for mode in ["mac", "windows"] {
            let options = try NativeCLIOptions.parse(arguments: [verb, "개발-vm", flag, mode, "--json"])
            XCTAssertEqual(options.command, .setCommandKey("개발-vm", mode: mode))
            XCTAssertTrue(options.json)
        }
        let args = [verb, "vm", flag, "mac"]
        for bad in [[verb, "vm"], [verb, "vm", flag], [verb, "vm", flag, "Mac"], [verb, "../vm", flag, "windows"],
                    args + [flag, "windows"], args + ["--network", "off"], args + ["--cpus", "1"],
                    args + ["--resolution", "auto"], ["set-resolution", "vm", flag, "mac"],
                    [verb, "vm", "--resolution", "auto"], ["start", "vm", flag, "windows"]] {
            XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: bad), "Accepted \(bad)")
        }
    }

    private func installedVM(_ fixture: HvfRuntimeSessionStoreFixture, mode: String? = nil) throws -> VMConfig {
        var saved = fixture.config("개발-vm")
        saved.commandKeyMode = mode
        saved.networkEnabled = false; saved.guestResolution = "1920x1080"
        fixture.save(saved)
        let media = HvfMediaLeaseSession.finalMediaPaths(saved)
        for path in [media.disk, media.vars] {
            let url = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: url)
        }
        return saved
    }

    func testRefuseMixedStaleAndPendingChoicesEvenForTheDefault() throws {
        let f = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        HvfOpenFilesAtLaunch.resetForTests()
        defer { HvfOpenFilesAtLaunch.resetForTests(); f.clean() }
        let saved = try installedVM(f), file = f.registration(saved), before = try Data(contentsOf: file)
        let library = try NativeRuntimeLibraryHandle.open(rootURL: f.root, create: false)
        let model = f.library(probe: probe), session = try XCTUnwrap(model.hvfRuntimeDetailSession(for: saved))
        var digest = try NativeRuntimeConfigurationIdentity.digest(config: saved)
        func send(_ mode: String?, resolution: String? = nil, cpu: Int? = nil,
                  schema: NativeRuntimeSettingsRequest.Operation = .commandKey,
                  deadline: TimeInterval = NativeRuntimeTransport.now + 2,
                  validate: () throws -> Void = {}) throws -> NativeRuntimeSettingsResponse.Outcome {
            let request = NativeRuntimeSettingsRequest(schema: schema, requestID: UUID().uuidString,
                library: library.identity, appInstanceID: UUID().uuidString, vmID: saved.slug, savedDigest: digest,
                cpuCount: cpu, memoryMiB: nil, networkEnabled: nil, durableDiskWritesEnabled: nil,
                startWithBridgeVM: nil, guestResolution: resolution, commandKeyMode: mode,
                retinaEnabled: nil, hardwareCursorEnabled: nil)
            return try model.setPreference(request, context: .init(deadline: deadline), validateOwner: validate)
        }
        XCTAssertEqual(try send("mac"), .modelUnavailable)
        HvfOpenFilesAtLaunch.libraryDidStart()
        XCTAssertThrowsError(try send(nil))
        XCTAssertThrowsError(try send("invalid"))
        XCTAssertThrowsError(try send("mac", resolution: "auto"))
        XCTAssertThrowsError(try send("windows", resolution: "auto", schema: .resolution))
        XCTAssertThrowsError(try send("mac", cpu: 2))
        XCTAssertThrowsError(try send(nil, cpu: 2, schema: .resources))
        XCTAssertThrowsError(try send(nil, resolution: "auto"))
        XCTAssertEqual(try send("windows", deadline: 0), .saveRefused)
        XCTAssertEqual(try send("windows", validate: { throw NativeRuntimeError.ownerUnavailable }), .saveRefused)
        session.openSettingsSheets.insert(ObjectIdentifier(self))
        XCTAssertEqual(try send("mac"), .busy)
        session.openSettingsSheets.remove(ObjectIdentifier(self))
        session.connectionState = .booting
        XCTAssertEqual(try send("windows"), .busy)
        XCTAssertEqual(session.config.commandKeyMode, .mac)
        XCTAssertNil(HvfHostSettingLiveSave.pending[saved.slug])
        // A real Settings change failed to publish at stop. Neither a no-op nor a
        // request matching that pending choice may discard it or report success.
        session.config.commandKeyMode = session.applyCommandKeyMode(.windows).mode
        session.connectionState = .stopped
        XCTAssertNotNil(HvfHostSettingLiveSave.saveIfStopped(session, publish: { _, _ in
            .notPublished(CocoaError(.fileWriteNoPermission))
        }))
        XCTAssertEqual(try send("mac"), .pendingSetting)
        XCTAssertEqual(try send("windows"), .pendingSetting)
        XCTAssertEqual(HvfHostSettingLiveSave.preview(saved).commandKeyMode, "windows")
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertNil(HvfHostSettingLiveSave.saveIfStopped(session))
        XCTAssertEqual(try send("mac"), .configurationChanged)
        let latest = try NativeLibraryReader.readConfig(rootURL: f.root, id: saved.slug)
        XCTAssertEqual(latest.commandKeyMode, "windows")

        // Even an unrelated deferred host setting blocks a rebind or a false no-op.
        digest = try NativeRuntimeConfigurationIdentity.digest(config: latest)
        session.connectionState = .booting
        XCTAssertNil(session.setStartWithBridgeVM(true))
        session.connectionState = .stopped
        XCTAssertEqual(try send("mac"), .pendingSetting)
        XCTAssertEqual(try send("windows"), .pendingSetting)
        XCTAssertTrue(session.startsWithBridgeVM)
        XCTAssertNil(HvfHostSettingLiveSave.saveIfStopped(session))
    }

    func testRepairRequiresAnExplicitChoiceEvenWhenTheFallbackIsMac() throws {
        let f = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        HvfOpenFilesAtLaunch.resetForTests(); HvfOpenFilesAtLaunch.libraryDidStart()
        defer { HvfOpenFilesAtLaunch.resetForTests(); f.clean() }
        var saved = try installedVM(f, mode: "private-unknown")
        let library = try NativeRuntimeLibraryHandle.open(rootURL: f.root, create: false)
        let model = f.library(probe: probe), session = try XCTUnwrap(model.hvfRuntimeDetailSession(for: saved))
        XCTAssertEqual(session.config.commandKeyMode, .mac)
        XCTAssertNil(try NativeCLISettings(rootURL: f.root, id: saved.slug).commandKeyMode)
        func send(_ operation: NativeRuntimeSettingsRequest.Operation, mode: String? = nil,
                  network: Bool? = nil) throws -> NativeRuntimeSettingsResponse.Outcome {
            let request = NativeRuntimeSettingsRequest(schema: operation, requestID: UUID().uuidString,
                library: library.identity, appInstanceID: UUID().uuidString, vmID: saved.slug,
                savedDigest: try NativeRuntimeConfigurationIdentity.digest(config: saved),
                cpuCount: nil, memoryMiB: nil, networkEnabled: network, durableDiskWritesEnabled: nil,
                startWithBridgeVM: nil, guestResolution: nil, commandKeyMode: mode,
                retinaEnabled: nil, hardwareCursorEnabled: nil)
            return try model.setPreference(request, context: .init(deadline: NativeRuntimeTransport.now + 2),
                                           validateOwner: library.validateCurrentIdentity)
        }
        XCTAssertEqual(try send(.network, network: true), .saved)
        saved.networkEnabled = true
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: f.root, id: saved.slug), saved)
        XCTAssertEqual(try send(.commandKey, mode: "mac"), .saved)
        saved.commandKeyMode = nil
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: f.root, id: saved.slug), saved)
        XCTAssertEqual(try send(.commandKey, mode: "mac"), .unchanged)
    }

    func testOwnerSavesAndClearsOnlyTheCommandKeyOverride() async throws {
        let f = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        HvfOpenFilesAtLaunch.resetForTests()
        defer { HvfOpenFilesAtLaunch.resetForTests(); f.clean() }
        let saved = try installedVM(f), root = f.root, id = saved.slug, file = f.registration(saved)
        let before = try Data(contentsOf: file)
        func command(_ mode: String) async -> NativeCLISetPreference {
            await Task.detached { NativeCLISetPreference.run(rootURL: root, id: id, commandKeyMode: mode) }.value
        }
        let unavailable = await command("windows")
        XCTAssertEqual(unavailable.exitStatus, 1)
        XCTAssertFalse(unavailable.complete)
        XCTAssertEqual(unavailable.changed, false)
        XCTAssertEqual(try Data(contentsOf: file), before)
        let library = try NativeRuntimeLibraryHandle.open(rootURL: root, create: false)
        let owner = try NativeRuntimeOwner(library: library)
        defer { owner.close() }
        let model = f.library(probe: probe), instance = UUID().uuidString
        let session = try XCTUnwrap(model.hvfRuntimeDetailSession(for: saved))
        session.guiStartWorker = { _ in XCTFail("Unexpected start"); return .init(result: .refused("No launches")) }
        let handlers = NativeRuntimeAppRequestHandlers(appInstanceID: instance, library: library.identity,
            validateOwner: { try owner.validateCurrentOwnership() }, retainedModel: { model })
        try handlers.serve(owner: owner) { request in
            try await NativeRuntimeAppObservation.response(request, library: library.identity,
                appInstanceID: instance, retainedModel: model)
        }
        HvfOpenFilesAtLaunch.libraryDidStart()
        probe.running = true
        let foreign = await command("mac")
        XCTAssertEqual(foreign.unavailableReason, "busy")
        probe.running = false
        let suspended = HvfSuspend.stateURL(bundlePath: saved.bundlePath)
        try Data([1]).write(to: suspended)
        let refused = await command("windows")
        XCTAssertEqual(refused.unavailableReason, "suspended")
        try FileManager.default.removeItem(at: suspended)
        let same = await command("mac")
        XCTAssertTrue(same.complete, same.text)
        XCTAssertEqual(same.changed, false)
        XCTAssertEqual(try Data(contentsOf: file), before)
        let result = await command("windows")
        XCTAssertEqual(result.exitStatus, 0, result.text)
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as? NSDictionary
        XCTAssertEqual(json, ["schema": "bridgevm.app-set-command-key.v1", "scope": "saved-configuration",
                              "vmID": id, "commandKeyMode": "windows", "complete": true, "changed": true] as NSDictionary)
        var expected = saved; expected.commandKeyMode = "windows"
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: root, id: id), expected)
        XCTAssertTrue(model.hvfRuntimeDetailSession(for: saved) === session)
        XCTAssertEqual(session.config.commandKeyMode, .windows)
        XCTAssertEqual(try NativeCLISettings(rootURL: root, id: id).commandKeyMode, "windows")
        let repeated = await command("windows")
        XCTAssertTrue(repeated.complete, repeated.text)
        XCTAssertEqual(repeated.changed, false)
        let exit = await Task.detached {
            NativeCLI.run(arguments: ["set-command-key", id, "--command-key", "mac", "--library", root.path])
        }.value
        XCTAssertEqual(exit, 0)
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: root, id: id), saved)
        XCTAssertNil(try NativeCLISettings(rootURL: root, id: id).commandKeyMode)
        XCTAssertEqual(session.config.commandKeyMode, .mac)
        XCTAssertFalse(session.hasActiveRuntimeWork)
    }
}
