import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class NativeCLISetRetinaTests: XCTestCase {
    func testRequiresOneExplicitRetinaSwitch() throws {
        let verb = "set-retina", flag = "--retina"
        XCTAssertTrue(try NativeCLIOptions.parse(arguments: [verb, "--help"]).showHelp)
        for choice in ["on", "off"] {
            let parsed = try NativeCLIOptions.parse(arguments: [verb, "개발-vm", flag, choice, "--json"])
            XCTAssertEqual(parsed.command, .setRetina("개발-vm", enabled: choice == "on"))
            XCTAssertTrue(parsed.json)
        }
        let args = [verb, "vm", flag, "off"]
        for bad in [[verb, "vm"], [verb, "vm", flag], [verb, "vm", flag, "auto"], [verb, "../vm", flag, "on"],
                    args + [flag, "on"], args + ["--resolution", "auto"], args + ["--auto-start", "on"],
                    args + ["--cpus", "1"], ["start", "vm", flag, "on"], [verb, "vm", "--network", "on"]] {
            XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: bad), "Accepted \(bad)")
        }
    }

    private func installedVM(_ f: HvfRuntimeSessionStoreFixture, id: String = "개발-vm",
                             driver: Bool = true, threeD: Bool = false) throws -> VMConfig {
        var vm = f.config(id)
        vm.virtioDisplayDriverInstalled = driver
        vm.experimental3DAllowed = threeD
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

    func testOnlyEligibleStoppedSessionsCanSaveEvenWhenAlreadyOff() throws {
        let f = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        HvfOpenFilesAtLaunch.resetForTests()
        defer { HvfOpenFilesAtLaunch.resetForTests(); f.clean() }
        let saved = try installedVM(f), before = try Data(contentsOf: f.registration(saved))
        let basic = try installedVM(f, id: "basic", driver: false)
        let threeD = try installedVM(f, id: "three-d", threeD: true)
        let handle = try NativeRuntimeLibraryHandle.open(rootURL: f.root, create: false)
        let model = f.library(probe: probe), session = try XCTUnwrap(model.hvfRuntimeDetailSession(for: saved))
        func send(_ vm: VMConfig, _ enabled: Bool?, key: String? = nil,
                  operation: NativeRuntimeSettingsRequest.Operation = .retina,
                  deadline: TimeInterval = NativeRuntimeTransport.now + 2) throws -> NativeRuntimeSettingsResponse.Outcome {
            let request = NativeRuntimeSettingsRequest(schema: operation, requestID: UUID().uuidString,
                library: handle.identity, appInstanceID: UUID().uuidString, vmID: vm.slug,
                savedDigest: try NativeRuntimeConfigurationIdentity.digest(config: vm), cpuCount: nil, memoryMiB: nil,
                networkEnabled: nil, durableDiskWritesEnabled: nil, startWithBridgeVM: nil, guestResolution: nil,
                commandKeyMode: key,
                retinaEnabled: enabled, hardwareCursorEnabled: nil)
            return try model.setPreference(request, context: .init(deadline: deadline), validateOwner: handle.validateCurrentIdentity)
        }
        XCTAssertEqual(try send(saved, false), .modelUnavailable)
        HvfOpenFilesAtLaunch.libraryDidStart()
        XCTAssertThrowsError(try send(saved, nil))
        XCTAssertThrowsError(try send(saved, false, key: "mac"))
        XCTAssertThrowsError(try send(saved, false, key: "mac", operation: .commandKey))
        for vm in [basic, threeD] {
            XCTAssertEqual(try send(vm, false), .unsupportedTarget)
            XCTAssertEqual(try send(vm, true), .unsupportedTarget)
            XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: f.root, id: vm.slug), vm)
        }
        session.config.virtioGpu2d = false
        XCTAssertEqual(try send(saved, false), .unsupportedTarget)
        session.config.virtioGpu2d = true
        session.config.retinaResolution = false
        XCTAssertEqual(try send(saved, false), .configurationChanged)
        session.config.retinaResolution = nil
        XCTAssertEqual(try send(saved, true, deadline: 0), .saveRefused)
        let draft = HvfVMSettingsDraft(session: session)
        draft.didAppear()
        XCTAssertEqual(try send(saved, false), .busy)
        draft.didDisappear()
        session.guiStartOperation = HvfGUIStartOperation(configuration: session.config)
        XCTAssertEqual(try send(saved, false), .busy)
        session.guiStartOperation = nil
        session.connectionState = .booting
        XCTAssertEqual(try send(saved, true), .busy)
        XCTAssertNil(session.config.retinaResolution)
        XCTAssertNil(HvfHostSettingLiveSave.pending[saved.slug])
        // A live choice that failed to publish still owns this setting, even for a disk no-op.
        XCTAssertNil(session.applyRetinaResolutionToggle(true).message)
        session.connectionState = .stopped
        XCTAssertNotNil(HvfHostSettingLiveSave.saveIfStopped(session, publish: { _, _ in
            .notPublished(CocoaError(.fileWriteOutOfSpace))
        }))
        XCTAssertEqual(try send(saved, false), .pendingSetting)
        XCTAssertEqual(try send(saved, true), .pendingSetting)
        XCTAssertEqual(HvfHostSettingLiveSave.preview(saved).retinaResolution, true)
        XCTAssertNotNil(session.hostSettingsSaveMessage)
        XCTAssertEqual(try Data(contentsOf: f.registration(saved)), before)
        XCTAssertNil(HvfHostSettingLiveSave.saveIfStopped(session))
        XCTAssertEqual(try send(saved, false), .configurationChanged)
        let latest = try NativeLibraryReader.readConfig(rootURL: f.root, id: saved.slug)
        session.connectionState = .booting
        XCTAssertNil(session.setStartWithBridgeVM(true))
        session.connectionState = .stopped
        XCTAssertEqual(try send(latest, true), .pendingSetting, "An unrelated unsaved preference also blocks a no-op")
        XCTAssertNil(HvfHostSettingLiveSave.saveIfStopped(session))
    }

    func testPending3DEnableKeepsTheSavedRetinaChoiceUntilRetry() throws {
        HvfOpenFilesAtLaunch.resetForTests(); HvfOpenFilesAtLaunch.libraryDidStart()
        defer { HvfOpenFilesAtLaunch.resetForTests() }
        for enabled in [false, true] {
            let f = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
            defer { f.clean() }
            let vm = try installedVM(f), model = f.library(probe: probe)
            let session = try XCTUnwrap(model.hvfRuntimeDetailSession(for: vm))
            if enabled { XCTAssertNil(session.applyRetinaResolutionToggle(true).message) }
            let saved = model.latestConfiguration(for: vm), before = try Data(contentsOf: f.registration(vm))
            session.connectionState = .connected(host: "fixture")
            HvfDisplayDriverFlag.record3D(true, session)
            probe.running = true; session.markStopped(); probe.running = false
            XCTAssertEqual(HvfDisplayDriverFlag.pending[vm.slug]?.use3D, true)
            let handle = try NativeRuntimeLibraryHandle.open(rootURL: f.root, create: false)
            for choice in [enabled, !enabled] {
                let request = NativeRuntimeSettingsRequest(schema: .retina, requestID: UUID().uuidString,
                    library: handle.identity, appInstanceID: UUID().uuidString, vmID: vm.slug,
                    savedDigest: try NativeRuntimeConfigurationIdentity.digest(config: saved), cpuCount: nil, memoryMiB: nil,
                    networkEnabled: nil, durableDiskWritesEnabled: nil, startWithBridgeVM: nil, guestResolution: nil,
                    commandKeyMode: nil, retinaEnabled: choice, hardwareCursorEnabled: nil)
                let result = try model.setPreference(request, context: .init(deadline: NativeRuntimeTransport.now + 2),
                                                     validateOwner: handle.validateCurrentIdentity)
                XCTAssertEqual(result, choice == enabled ? .unchanged : .pendingSetting)
            }
            XCTAssertEqual(try Data(contentsOf: f.registration(vm)), before)
            XCTAssertNil(HvfDisplayDriverFlag.saveIfStopped(session))
            XCTAssertTrue(session.config.virtioGpu3d)
            XCTAssertEqual(model.latestConfiguration(for: vm).retinaResolution, saved.retinaResolution)
        }
    }

    func testOwnerPreservesOmissionAndSavesExplicitOffOnlyAfterOn() async throws {
        let f = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        HvfOpenFilesAtLaunch.resetForTests(); HvfOpenFilesAtLaunch.libraryDidStart()
        defer { HvfOpenFilesAtLaunch.resetForTests(); f.clean() }
        let saved = try installedVM(f), file = f.registration(saved), before = try Data(contentsOf: file)
        let root = f.root, id = saved.slug
        func command(_ enabled: Bool) async -> NativeCLISetPreference {
            await Task.detached { NativeCLISetPreference.run(rootURL: root, id: id, retinaEnabled: enabled) }.value
        }
        let absent = await command(true)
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
        probe.running = true
        let foreign = await command(false)
        XCTAssertEqual(foreign.unavailableReason, "busy")
        probe.running = false
        let suspended = HvfSuspend.stateURL(bundlePath: saved.bundlePath)
        try Data([1]).write(to: suspended)
        let refused = await command(false)
        XCTAssertEqual(refused.unavailableReason, "suspended")
        try FileManager.default.removeItem(at: suspended)
        XCTAssertEqual(try Data(contentsOf: file), before)
        var expected = saved
        let cases: [(enabled: Bool, stored: Bool?, changed: Bool)] = [
            (false, nil, false), (true, true, true), (true, true, false),
            (false, false, true), (false, false, false), (true, true, true)
        ]
        for (enabled, stored, changed) in cases {
            let previous = try Data(contentsOf: file)
            let result = await command(enabled)
            XCTAssertEqual(result.exitStatus, 0, result.text)
            let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as? NSDictionary
            XCTAssertEqual(json, ["schema": "bridgevm.app-set-retina.v1", "scope": "saved-configuration",
                                  "vmID": id, "retinaEnabled": enabled, "complete": true, "changed": changed] as NSDictionary)
            if !changed { XCTAssertEqual(try Data(contentsOf: file), previous) }
            expected.retinaResolution = stored
            XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: root, id: id), expected)
            XCTAssertEqual(try NativeCLISettings(rootURL: root, id: id).retinaResolution, stored)
            XCTAssertTrue(model.hvfRuntimeDetailSession(for: saved) === session)
            XCTAssertEqual(session.config.retinaResolution, stored)
            XCTAssertNil(session.displayResize.sent)
            XCTAssertFalse(session.hasActiveRuntimeWork)
        }
        let paths = HvfMediaLeaseSession.finalMediaPaths(saved)
        try FileManager.default.removeItem(atPath: paths.vars)
        let missing = await command(true)
        XCTAssertEqual(missing.unavailableReason, "mediaUnavailable")
    }
}
