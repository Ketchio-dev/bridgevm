import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class NativeCLISetAutoStartTests: XCTestCase {
    func testAutoStartRequiresOneChoiceAndOneVM() throws {
        let verb = "set-auto-start", flag = "--auto-start"
        let args = [verb, "개발-vm", flag, "off", "--json"]
        let options = try NativeCLIOptions.parse(arguments: args)
        XCTAssertTrue(options.json)
        XCTAssertEqual(options.command, .setAutoStart("개발-vm", enabled: false))
        XCTAssertTrue(try NativeCLIOptions.parse(arguments: [verb, "--help"]).showHelp)
        for bad in [[verb, "vm"], [verb, "vm", flag], [verb, "vm", flag, "true"], [verb, "../vm", flag, "on"],
                    args + [flag, "on"], args + ["--durable-disk-writes", "on"], args + ["--cpus", "1"],
                    [verb, "vm", "--network", "on"], ["set-network", "vm", flag, "on"], ["start", "vm", flag, "off"]] {
            XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: bad), "Accepted \(bad)")
        }
    }

    private func installedVM(_ f: HvfRuntimeSessionStoreFixture) throws -> VMConfig {
        var saved = f.config("개발-vm")
        saved.networkEnabled = false; saved.durableDiskWritesEnabled = true
        f.save(saved)
        let paths = HvfMediaLeaseSession.finalMediaPaths(saved)
        for path in [paths.disk, paths.vars] {
            let url = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: url)
        }
        return saved
    }

    func testStartupAndPendingSettingsCannotRaceTheSave() throws {
        let f = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        HvfOpenFilesAtLaunch.resetForTests()
        defer { HvfOpenFilesAtLaunch.resetForTests(); f.clean() }
        let saved = try installedVM(f), file = f.registration(saved), before = try Data(contentsOf: file)
        let library = try NativeRuntimeLibraryHandle.open(rootURL: f.root, create: false)
        let model = f.library(probe: probe), session = try XCTUnwrap(model.hvfRuntimeDetailSession(for: saved))
        let digest = try NativeRuntimeConfigurationIdentity.digest(config: saved)
        func send(_ enabled: Bool?, network: Bool? = nil) throws -> NativeRuntimeSettingsResponse.Outcome {
            let request = NativeRuntimeSettingsRequest(schema: .autoStart, requestID: UUID().uuidString,
                library: library.identity, appInstanceID: UUID().uuidString, vmID: saved.slug, savedDigest: digest,
                cpuCount: nil, memoryMiB: nil, networkEnabled: network, durableDiskWritesEnabled: nil, startWithBridgeVM: enabled, guestResolution: nil, commandKeyMode: nil,
                retinaEnabled: nil, hardwareCursorEnabled: nil)
            return try model.setPreference(request, context: .init(deadline: NativeRuntimeTransport.now + 2),
                                           validateOwner: library.validateCurrentIdentity)
        }
        XCTAssertEqual(try send(true), .modelUnavailable, "The current launch can still select VMs")
        HvfOpenFilesAtLaunch.libraryDidStart()
        XCTAssertThrowsError(try send(nil))
        XCTAssertThrowsError(try send(true, network: true))
        session.openSettingsSheets.insert(ObjectIdentifier(self))
        XCTAssertEqual(try send(true), .busy)
        session.openSettingsSheets.remove(ObjectIdentifier(self))
        session.connectionState = .booting
        XCTAssertEqual(try send(true), .busy)
        XCTAssertNil(HvfHostSettingLiveSave.pending[saved.slug], "CLI must never queue a change for the stop")
        // The GUI, unlike the CLI, can have a live change still waiting to be saved.
        XCTAssertNil(session.setStartWithBridgeVM(true))
        session.connectionState = .stopped
        XCTAssertNotNil(HvfHostSettingLiveSave.saveIfStopped(session, publish: { _, _ in
            .notPublished(CocoaError(.fileWriteNoPermission))
        }))
        XCTAssertEqual(try send(false), .pendingSetting, "Not an unchanged off: Settings still shows on")
        XCTAssertEqual(try send(true), .pendingSetting)
        XCTAssertTrue(session.startsWithBridgeVM)
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertNil(HvfHostSettingLiveSave.saveIfStopped(session))
        XCTAssertEqual(try send(false), .configurationChanged, "A stale request cannot undo a newer save")
        XCTAssertEqual(try NativeCLISettings(rootURL: f.root, id: saved.slug).startWithBridgeVM, true)
    }

    func testOwnerSavesOnlyThisVMForFutureAppLaunchesWithoutStartingIt() async throws {
        let f = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        HvfOpenFilesAtLaunch.resetForTests()
        defer { HvfOpenFilesAtLaunch.resetForTests(); f.clean() }
        let saved = try installedVM(f), root = f.root, id = saved.slug, file = f.registration(saved)
        let other = f.config("other"); f.save(other)
        let before = try Data(contentsOf: file), untouched = try Data(contentsOf: f.registration(other))
        func command(_ enabled: Bool) async -> NativeCLISetPreference {
            await Task.detached { NativeCLISetPreference.run(rootURL: root, id: id, startWithBridgeVM: enabled) }.value
        }
        let unavailable = await command(true)
        XCTAssertEqual(unavailable.exitStatus, 1)
        XCTAssertEqual(try Data(contentsOf: file), before)
        let library = try NativeRuntimeLibraryHandle.open(rootURL: root, create: false)
        let owner = try NativeRuntimeOwner(library: library)
        defer { owner.close() }
        let model = f.library(probe: probe), instance = UUID().uuidString
        let session = try XCTUnwrap(model.hvfRuntimeDetailSession(for: saved))
        session.guiStartWorker = { _ in XCTFail("Unexpected start"); return .init(result: .refused("No launches")) }
        session.processLaunch = { _ in XCTFail("Unexpected process"); throw CocoaError(.featureUnsupported) }
        let handlers = NativeRuntimeAppRequestHandlers(appInstanceID: instance, library: library.identity,
            validateOwner: { try owner.validateCurrentOwnership() }, retainedModel: { model })
        try handlers.serve(owner: owner) { request in
            try await NativeRuntimeAppObservation.response(request, library: library.identity,
                appInstanceID: instance, retainedModel: model)
        }
        HvfOpenFilesAtLaunch.libraryDidStart()
        let same = await command(false)
        XCTAssertTrue(same.complete, same.text)
        XCTAssertEqual(same.changed, false)
        XCTAssertEqual(try Data(contentsOf: file), before, "Absent means off; no rewrite")
        let on = await command(true)
        XCTAssertEqual(on.exitStatus, 0, on.text)
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(on)) as? NSDictionary
        XCTAssertEqual(json, ["schema": "bridgevm.app-set-auto-start.v1", "scope": "saved-configuration",
                              "vmID": id, "startWithBridgeVM": true, "complete": true, "changed": true] as NSDictionary)
        var expected = saved; expected.startWithBridgeVM = true
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: root, id: id), expected)
        XCTAssertTrue(model.hvfRuntimeDetailSession(for: saved) === session)
        XCTAssertTrue(session.startsWithBridgeVM)
        XCTAssertFalse(session.hasActiveRuntimeWork)
        let repeated = await command(true)
        XCTAssertTrue(repeated.complete, repeated.text)
        XCTAssertEqual(repeated.changed, false)
        // Inspect the real selection only, never ControlAutoStart.launch or a start request.
        XCTAssertEqual(ControlAutoStart.selection(model.vms, optionHeld: false), [expected])
        XCTAssertTrue(ControlAutoStart.selection(model.vms, optionHeld: true).isEmpty)
        let state = HvfSuspend.stateURL(bundlePath: saved.bundlePath)
        try Data([1]).write(to: state)
        XCTAssertTrue(ControlAutoStart.isStartable(expected, library: model), "A later app launch can resume a suspension")
        let suspended = await command(false)
        XCTAssertEqual(suspended.unavailableReason, "suspended")
        XCTAssertTrue(suspended.text.contains("Option"), "Offer a non-destructive way to skip automatic startup")
        XCTAssertEqual(try Data(contentsOf: state), Data([1]))
        XCTAssertEqual(try NativeCLISettings(rootURL: root, id: id).startWithBridgeVM, true)
        try FileManager.default.removeItem(at: state)
        let exit = await Task.detached {
            NativeCLI.run(arguments: ["set-auto-start", id, "--auto-start", "off", "--library", root.path])
        }.value
        XCTAssertEqual(exit, 0)
        expected.startWithBridgeVM = false
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: root, id: id), expected)
        XCTAssertTrue(ControlAutoStart.selection(model.vms, optionHeld: false).isEmpty)
        XCTAssertFalse(session.startsWithBridgeVM)
        XCTAssertFalse(session.hasActiveRuntimeWork)
        XCTAssertEqual(try Data(contentsOf: f.registration(other)), untouched)
    }
}
