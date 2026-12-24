import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class NativeCLISetHardwareCursorTests: XCTestCase {
    func testRequiresOneHardwareCursorChoiceForOneVM() throws {
        let verb = "set-hardware-cursor", flag = "--hardware-cursor"
        XCTAssertTrue(try NativeCLIOptions.parse(arguments: [verb, "--help"]).showHelp)
        for choice in ["on", "off"] {
            let options = try NativeCLIOptions.parse(arguments: [verb, "개발-vm", flag, choice, "--json"])
            XCTAssertEqual(options.command, .setHardwareCursor("개발-vm", enabled: choice == "on"))
            XCTAssertTrue(options.json)
        }
        let args = [verb, "vm", flag, "on"]
        for bad in [[verb, "vm"], [verb, "vm", flag], [verb, "vm", flag, "auto"], [verb, "../vm", flag, "on"],
                    args + [flag, "off"], args + ["--retina", "off"], args + ["--resolution", "auto"],
                    args + ["--cpus", "1"], ["start", "vm", flag, "on"], [verb, "vm", "--network", "on"]] {
            XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: bad), "Accepted \(bad)")
        }
    }

    private func installedVM(_ f: HvfRuntimeSessionStoreFixture, id: String = "개발-vm",
                             driver: Bool? = true, cursor: Bool? = nil) throws -> VMConfig {
        var vm = f.config(id)
        vm.virtioDisplayDriverInstalled = driver
        vm.hardwareCursor = cursor
        vm.retinaResolution = false
        vm.guestResolution = "1920x1080"
        vm.commandKeyMode = "windows"
        f.save(vm)
        let paths = HvfMediaLeaseSession.finalMediaPaths(vm)
        for path in [paths.disk, paths.vars] {
            let url = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: url)
        }
        return vm
    }

    func testOwnerRejectsIneligibleBusyMixedAndPendingChangesBeforeNoOp() throws {
        let f = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        HvfOpenFilesAtLaunch.resetForTests()
        defer { HvfOpenFilesAtLaunch.resetForTests(); f.clean() }
        let saved = try installedVM(f), file = f.registration(saved), before = try Data(contentsOf: file)
        let basic = try installedVM(f, id: "basic", driver: nil)
        let handle = try NativeRuntimeLibraryHandle.open(rootURL: f.root, create: false)
        let model = f.library(probe: probe), session = try XCTUnwrap(model.hvfRuntimeDetailSession(for: saved))
        func send(_ vm: VMConfig, _ enabled: Bool?, retina: Bool? = nil,
                  operation: NativeRuntimeSettingsRequest.Operation = .hardwareCursor,
                  deadline: TimeInterval = NativeRuntimeTransport.now + 2) throws -> NativeRuntimeSettingsResponse.Outcome {
            let request = NativeRuntimeSettingsRequest(schema: operation, requestID: UUID().uuidString,
                library: handle.identity, appInstanceID: UUID().uuidString, vmID: vm.slug,
                savedDigest: try NativeRuntimeConfigurationIdentity.digest(config: vm), cpuCount: nil, memoryMiB: nil,
                networkEnabled: nil, durableDiskWritesEnabled: nil, startWithBridgeVM: nil, guestResolution: nil,
                commandKeyMode: nil, retinaEnabled: retina, hardwareCursorEnabled: enabled)
            return try model.setPreference(request, context: .init(deadline: deadline), validateOwner: handle.validateCurrentIdentity)
        }
        XCTAssertEqual(try send(saved, true), .modelUnavailable)
        HvfOpenFilesAtLaunch.libraryDidStart()
        XCTAssertThrowsError(try send(saved, nil))
        XCTAssertThrowsError(try send(saved, nil, retina: false))
        XCTAssertThrowsError(try send(saved, false, retina: true))
        XCTAssertThrowsError(try send(saved, true, retina: false, operation: .retina))
        XCTAssertEqual(try send(basic, true), .unsupportedTarget)
        XCTAssertEqual(try send(basic, false), .unsupportedTarget)
        XCTAssertEqual(try send(saved, false, deadline: 0), .saveRefused)
        let draft = HvfVMSettingsDraft(session: session)
        draft.didAppear()
        XCTAssertEqual(try send(saved, true), .busy)
        draft.didDisappear()
        session.guiStartOperation = HvfGUIStartOperation(configuration: session.config)
        XCTAssertEqual(try send(saved, true), .busy)
        session.guiStartOperation = nil
        session.connectionState = .connected(host: "fixture")
        XCTAssertEqual(try send(saved, false), .busy)
        XCTAssertNil(session.setStartWithBridgeVM(true))
        session.connectionState = .stopped
        XCTAssertEqual(try send(saved, true), .pendingSetting)
        XCTAssertEqual(try send(saved, false), .pendingSetting)
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertNil(HvfHostSettingLiveSave.saveIfStopped(session))
        XCTAssertEqual(try send(saved, true), .configurationChanged)

        // Display-driver work has a separate pending store. A failed 3D save at stop
        // must not be mistaken for a confirmed pointer choice, even for the default.
        let latest = model.latestConfiguration(for: saved), snapshot = try Data(contentsOf: file)
        session.connectionState = .connected(host: "fixture")
        XCTAssertNil(HvfDisplayDriverFlag.record3D(true, session))
        session.connectionState = .stopped
        XCTAssertNotNil(HvfDisplayDriverFlag.saveIfStopped(session, publish: { _, _ in
            .notPublished(CocoaError(.fileWriteOutOfSpace))
        }))
        XCTAssertEqual(try send(latest, true), .pendingSetting)
        XCTAssertEqual(try send(latest, false), .pendingSetting)
        XCTAssertEqual(try send(latest, nil, retina: false, operation: .retina), .unchanged,
                       "The pointer guard must not change other setters")
        XCTAssertEqual(HvfDisplayDriverFlag.pending[saved.slug], .init(use3D: true))
        XCTAssertNotNil(session.displayDriverFlagMessage)
        XCTAssertEqual(try Data(contentsOf: file), snapshot)
        XCTAssertNil(HvfDisplayDriverFlag.saveIfStopped(session))
        let threeD = model.latestConfiguration(for: saved)
        XCTAssertTrue(session.config.virtioGpu3d)
        XCTAssertTrue(HvfHardwareCursorToggle.isShown(threeD))
        XCTAssertEqual(try send(threeD, false), .saved, "Settings allows saving the choice even with 3D enabled")
        var expected = threeD; expected.hardwareCursor = false
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: f.root, id: saved.slug), expected)
        XCTAssertFalse(session.guestHardwareCursorWanted)
    }

    func testOwnerSavesOnlyThePointerChoiceAndClearsEvenExplicitTrue() async throws {
        let f = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        HvfOpenFilesAtLaunch.resetForTests(); HvfOpenFilesAtLaunch.libraryDidStart()
        defer { HvfOpenFilesAtLaunch.resetForTests(); f.clean() }
        let saved = try installedVM(f, cursor: true), file = f.registration(saved), before = try Data(contentsOf: file)
        let root = f.root, id = saved.slug
        func command(_ enabled: Bool) async -> NativeCLISetPreference {
            await Task.detached { NativeCLISetPreference.run(rootURL: root, id: id, hardwareCursorEnabled: enabled) }.value
        }
        let absent = await command(false)
        XCTAssertEqual(absent.exitStatus, 1)
        XCTAssertEqual(absent.changed, false)
        let handle = try NativeRuntimeLibraryHandle.open(rootURL: root, create: false)
        let owner = try NativeRuntimeOwner(library: handle)
        defer { owner.close() }
        let model = f.library(probe: probe), instance = UUID().uuidString
        let session = try XCTUnwrap(model.hvfRuntimeDetailSession(for: saved))
        session.guiStartWorker = { _ in XCTFail("Unexpected start"); return .init(result: .refused("No launches")) }
        let handlers = NativeRuntimeAppRequestHandlers(appInstanceID: instance, library: handle.identity,
            validateOwner: { try owner.validateCurrentOwnership() }, retainedModel: { model })
        try handlers.serve(owner: owner) { request in
            try await NativeRuntimeAppObservation.response(request, library: handle.identity,
                appInstanceID: instance, retainedModel: model)
        }
        let suspended = HvfSuspend.stateURL(bundlePath: saved.bundlePath)
        try Data([1]).write(to: suspended)
        let refused = await command(false)
        XCTAssertEqual(refused.unavailableReason, "suspended")
        try FileManager.default.removeItem(at: suspended)
        XCTAssertEqual(try Data(contentsOf: file), before)
        let unrelated = await Task.detached { NativeCLISetPreference.run(rootURL: root, id: id, networkEnabled: false) }.value
        XCTAssertTrue(unrelated.complete, unrelated.text)
        var expected = saved; expected.networkEnabled = false
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: root, id: id), expected)
        XCTAssertEqual(try NativeCLISettings(rootURL: root, id: id).hardwareCursor, true)
        for (enabled, changed) in [(true, true), (true, false), (false, true), (false, false), (true, true)] {
            let previous = try Data(contentsOf: file)
            let result = await command(enabled)
            XCTAssertEqual(result.exitStatus, 0, result.text)
            let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as? NSDictionary
            XCTAssertEqual(json, ["schema": "bridgevm.app-set-hardware-cursor.v1", "scope": "saved-configuration",
                                  "vmID": id, "hardwareCursorEnabled": enabled, "complete": true, "changed": changed] as NSDictionary)
            if !changed { XCTAssertEqual(try Data(contentsOf: file), previous) }
            expected.hardwareCursor = enabled ? nil : false
            let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            XCTAssertEqual(raw.keys.contains("hardwareCursor"), !enabled, "On removes the key rather than writing null")
            XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: root, id: id), expected)
            XCTAssertEqual(try NativeCLISettings(rootURL: root, id: id).hardwareCursor, expected.hardwareCursor)
            XCTAssertTrue(model.hvfRuntimeDetailSession(for: saved) === session)
            XCTAssertEqual(session.config.libraryContext?.config, expected)
            XCTAssertEqual(session.guestHardwareCursorWanted, enabled)
            XCTAssertFalse(session.hasActiveRuntimeWork)
            XCTAssertFalse(FileManager.default.fileExists(atPath: session.config.ctlFilePath))
        }
        probe.running = true
        let busy = await command(true)
        XCTAssertEqual(busy.unavailableReason, "busy")
        probe.running = false
        try FileManager.default.removeItem(atPath: HvfMediaLeaseSession.finalMediaPaths(saved).vars)
        let missing = await command(true)
        XCTAssertEqual(missing.unavailableReason, "mediaUnavailable")
    }
}
