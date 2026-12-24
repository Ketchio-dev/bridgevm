import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class NativeCLISetResolutionTests: XCTestCase {
    func testResolutionRequiresOneOrdinaryPickerChoiceOrExplicitAuto() throws {
        let verb = "set-resolution", flag = "--resolution"
        XCTAssertTrue(try NativeCLIOptions.parse(arguments: [verb, "--help"]).showHelp)
        for mode in ["auto"] + HvfGuestResolutionPicker.resolutions {
            let options = try NativeCLIOptions.parse(arguments: [verb, "개발-vm", flag, mode, "--json"])
            XCTAssertTrue(options.json)
            XCTAssertEqual(options.command, .setResolution("개발-vm", mode: mode))
        }
        let args = [verb, "vm", flag, "auto"]
        for bad in [[verb, "vm"], [verb, "vm", flag], [verb, "vm", flag, "1600x900"],
                    [verb, "vm", flag, " 1280x800"], [verb, "../vm", flag, "auto"], args + [flag, "1280x800"],
                    args + ["--auto-start", "off"], args + ["--cpus", "1"], ["start", "vm", flag, "auto"],
                    ["set-network", "vm", "--network", "on", flag, "auto"],
                    ["create-windows", "--help", flag, "auto"]] {
            XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: bad), "Accepted \(bad)")
        }
    }

    private func installedVM(_ f: HvfRuntimeSessionStoreFixture, resolution: String? = nil) throws -> VMConfig {
        var saved = f.config("개발-vm")
        saved.guestResolution = resolution
        saved.networkEnabled = false; saved.virtioDisplayDriverInstalled = true; saved.retinaResolution = true
        f.save(saved)
        let media = HvfMediaLeaseSession.finalMediaPaths(saved)
        for path in [media.disk, media.vars] {
            let url = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: url)
        }
        return saved
    }

    func testRejectsUnsafeOrMixedRequestsBeforeClearingAnUnrecognizedOverride() throws {
        let f = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        HvfOpenFilesAtLaunch.resetForTests()
        defer { HvfOpenFilesAtLaunch.resetForTests(); f.clean() }
        let saved = try installedVM(f, resolution: "3840x2160"), file = f.registration(saved)
        let before = try Data(contentsOf: file), digest = try NativeRuntimeConfigurationIdentity.digest(config: saved)
        let library = try NativeRuntimeLibraryHandle.open(rootURL: f.root, create: false)
        let model = f.library(probe: probe), session = try XCTUnwrap(model.hvfRuntimeDetailSession(for: saved))
        func send(_ mode: String?, autoStart: Bool? = nil, schema: NativeRuntimeSettingsRequest.Operation = .resolution,
                  deadline: TimeInterval = NativeRuntimeTransport.now + 2) throws -> NativeRuntimeSettingsResponse.Outcome {
            let request = NativeRuntimeSettingsRequest(schema: schema, requestID: UUID().uuidString,
                library: library.identity, appInstanceID: UUID().uuidString, vmID: saved.slug, savedDigest: digest,
                cpuCount: nil, memoryMiB: nil, networkEnabled: nil, durableDiskWritesEnabled: nil,
                startWithBridgeVM: autoStart, guestResolution: mode, commandKeyMode: nil,
                retinaEnabled: nil, hardwareCursorEnabled: nil)
            return try model.setPreference(request, context: .init(deadline: deadline), validateOwner: library.validateCurrentIdentity)
        }
        XCTAssertEqual(try send("auto"), .modelUnavailable)
        HvfOpenFilesAtLaunch.libraryDidStart()
        XCTAssertThrowsError(try send(nil))
        XCTAssertThrowsError(try send("1600x900"), "Custom firmware modes are not ordinary picker choices")
        XCTAssertThrowsError(try send("auto", autoStart: true))
        XCTAssertThrowsError(try send("auto", autoStart: true, schema: .autoStart))
        session.connectionState = .booting
        XCTAssertEqual(try send("auto"), .busy)
        session.connectionState = .stopped
        session.openSettingsSheets.insert(ObjectIdentifier(self))
        XCTAssertEqual(try send("auto"), .busy)
        session.openSettingsSheets.remove(ObjectIdentifier(self))
        let state = HvfSuspend.stateURL(bundlePath: saved.bundlePath)
        try Data([1]).write(to: state)
        XCTAssertEqual(try send("auto"), .suspended)
        try FileManager.default.removeItem(at: state)
        XCTAssertEqual(try send("auto", deadline: 0), .saveRefused)
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertNil(try NativeCLISettings(rootURL: f.root, id: saved.slug).guestResolution)
        XCTAssertEqual(try send("auto"), .saved, "Omitted from sanitized readback does not mean absent on disk")
        XCTAssertNil(session.config.guestResolution)
        XCTAssertEqual(try send("1280x800"), .configurationChanged, "The old digest must not authorize another save")
        var expected = saved; expected.guestResolution = nil
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: f.root, id: saved.slug), expected)
    }

    func testOwnerSavesStartupOverrideAndAutoWithoutResizingOrStarting() async throws {
        let f = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        HvfOpenFilesAtLaunch.resetForTests()
        defer { HvfOpenFilesAtLaunch.resetForTests(); f.clean() }
        let saved = try installedVM(f), id = saved.slug, root = f.root, file = f.registration(saved)
        let before = try Data(contentsOf: file)
        func command(_ mode: String) async -> NativeCLISetPreference {
            await Task.detached { NativeCLISetPreference.run(rootURL: root, id: id, guestResolution: mode) }.value
        }
        let unavailable = await command("1920x1080")
        XCTAssertEqual(unavailable.exitStatus, 1)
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
        probe.running = true
        let busy = await command("auto")
        XCTAssertEqual(busy.unavailableReason, "busy", "Even a no-op requires a stopped VM")
        probe.running = false
        let same = await command("auto")
        XCTAssertTrue(same.complete, same.text)
        XCTAssertEqual(same.changed, false)
        XCTAssertEqual(try Data(contentsOf: file), before)
        let result = await command("1920x1080")
        XCTAssertEqual(result.exitStatus, 0, result.text)
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as? NSDictionary
        XCTAssertEqual(json, ["schema": "bridgevm.app-set-resolution.v1", "scope": "saved-configuration",
                              "vmID": id, "guestResolution": "1920x1080", "complete": true, "changed": true] as NSDictionary)
        var expected = saved; expected.guestResolution = "1920x1080"
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: root, id: id), expected)
        XCTAssertTrue(model.hvfRuntimeDetailSession(for: saved) === session)
        XCTAssertEqual(session.config.guestResolution, expected.guestResolution)
        let settings = try NativeCLISettings(rootURL: root, id: id)
        XCTAssertEqual(settings.guestResolution, expected.guestResolution)
        XCTAssertTrue(settings.text.contains("Startup resolution: 1920x1080"), settings.text)
        let repeated = await command("1920x1080")
        XCTAssertTrue(repeated.complete, repeated.text)
        XCTAssertEqual(repeated.changed, false)
        let clear = await command("auto")
        XCTAssertTrue(clear.complete, clear.text)
        XCTAssertEqual(clear.changed, true)
        XCTAssertEqual(clear.guestResolution, "auto")
        XCTAssertNil(session.config.guestResolution)
        let automatic = try NativeCLISettings(rootURL: root, id: id)
        XCTAssertNil(automatic.guestResolution)
        XCTAssertTrue(automatic.text.contains("Startup resolution: firmware setting"))
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: root, id: id), saved)
        XCTAssertFalse(session.hasActiveRuntimeWork)
        XCTAssertNil(session.displayResize.sent)
    }
}
