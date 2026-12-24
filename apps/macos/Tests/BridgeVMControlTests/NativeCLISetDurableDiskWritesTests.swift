import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class NativeCLISetDurableDiskWritesTests: XCTestCase {
    func testRequiresOneExplicitDiskChoiceAndNoOtherSetting() throws {
        let verb = "set-durable-disk-writes", flag = "--durable-disk-writes"
        let args = [verb, "개발-vm", flag, "off", "--json"]
        let options = try NativeCLIOptions.parse(arguments: args)
        XCTAssertTrue(options.json)
        XCTAssertEqual(options.command, .setDurableDiskWrites("개발-vm", enabled: false))
        XCTAssertTrue(try NativeCLIOptions.parse(arguments: [verb, "--help"]).showHelp)
        for bad in [[verb, "vm"], [verb, "vm", flag], [verb, "vm", flag, "true"], [verb, "../vm", flag, "on"],
                    args + [flag, "on"], args + ["--network", "on"], args + ["--cpus", "1", "--memory-mib", "2048"],
                    [verb, "vm", "--network", "on"], ["set-network", "vm", flag, "off"], ["settings", "vm", flag, "on"],
                    ["set-resources", "vm", "--cpus", "1", "--memory-mib", "2048", flag, "on"]] {
            XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: bad), "Accepted \(bad)")
        }
    }

    private func installedVM(_ f: HvfRuntimeSessionStoreFixture) throws -> VMConfig {
        var saved = f.config("개발-vm")
        saved.networkEnabled = false; saved.memMiB = 5120; saved.cpuCount = 1
        f.save(saved)
        let paths = HvfMediaLeaseSession.finalMediaPaths(saved)
        for path in [paths.disk, paths.vars] {
            let url = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: url)
        }
        return saved
    }

    func testDiskRequestRequiresExclusivePayloadAndStoppedCurrentRegistration() throws {
        let f = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { f.clean() }
        let saved = try installedVM(f), file = f.registration(saved), before = try Data(contentsOf: file)
        let library = try NativeRuntimeLibraryHandle.open(rootURL: f.root, create: false)
        let model = f.library(probe: probe), session = try XCTUnwrap(model.hvfRuntimeDetailSession(for: saved))
        let digest = try NativeRuntimeConfigurationIdentity.digest(config: saved)
        func send(_ enabled: Bool?, network: Bool? = nil, schema: NativeRuntimeSettingsRequest.Operation = .durableDiskWrites,
                  validate: () throws -> Void = {}) throws -> NativeRuntimeSettingsResponse.Outcome {
            let request = NativeRuntimeSettingsRequest(schema: schema, requestID: UUID().uuidString,
                library: library.identity, appInstanceID: UUID().uuidString, vmID: saved.slug, savedDigest: digest,
                cpuCount: nil, memoryMiB: nil, networkEnabled: network, durableDiskWritesEnabled: enabled, startWithBridgeVM: nil, guestResolution: nil, commandKeyMode: nil,
                retinaEnabled: nil, hardwareCursorEnabled: nil)
            return try model.setPreference(request, context: .init(deadline: NativeRuntimeTransport.now + 2),
                                           validateOwner: validate)
        }
        XCTAssertThrowsError(try send(nil))
        XCTAssertThrowsError(try send(true, network: true))
        XCTAssertThrowsError(try send(true, network: true, schema: .network))
        probe.running = true
        XCTAssertEqual(try send(false), .busy, "Even an effective no-op requires a stopped VM")
        probe.running = false
        session.connectionState = .booting
        XCTAssertEqual(try send(true), .busy)
        session.connectionState = .stopped
        let state = HvfSuspend.stateURL(bundlePath: saved.bundlePath)
        try Data([1]).write(to: state)
        XCTAssertEqual(try send(true), .suspended)
        try FileManager.default.removeItem(at: state)
        let media = HvfMediaLeaseSession.finalMediaPaths(saved)
        try FileManager.default.removeItem(atPath: media.vars)
        try FileManager.default.createSymbolicLink(atPath: media.vars, withDestinationPath: media.disk)
        XCTAssertEqual(try send(true), .mediaUnavailable)
        try FileManager.default.removeItem(atPath: media.vars)
        try Data([1]).write(to: URL(fileURLWithPath: media.vars))
        XCTAssertEqual(try send(true, validate: { throw NativeRuntimeError.ownerUnavailable }), .saveRefused)
        XCTAssertEqual(try send(false), .unchanged)
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertEqual(try send(true), .saved)
        XCTAssertTrue(session.config.durableDiskWrites)
        XCTAssertEqual(try send(false), .configurationChanged, "A stale request must not undo a newer save")
        var expected = saved; expected.durableDiskWritesEnabled = true
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: f.root, id: saved.slug), expected)
    }

    func testCLIUsesOwnerAndRestoresOrderedDefaultForNextStart() async throws {
        let f = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { f.clean() }
        let saved = try installedVM(f), root = f.root, id = saved.slug, file = f.registration(saved)
        func command(_ enabled: Bool) async -> NativeCLISetPreference {
            await Task.detached { NativeCLISetPreference.run(rootURL: root, id: id, durableDiskWritesEnabled: enabled) }.value
        }
        let before = try Data(contentsOf: file)
        let unavailable = await command(true)
        XCTAssertEqual(unavailable.exitStatus, 1)
        XCTAssertEqual(try Data(contentsOf: file), before)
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
        func checkNextBoot(_ enabled: Bool) throws {
            let stored = try NativeLibraryReader.readConfig(rootURL: root, id: id)
            let config = try XCTUnwrap(HvfEngineConfig.libraryVM(stored, rootURL: root))
            let arguments = config.runnerArguments(manifestPath: "m", runnerPath: "r", firmwareCodePath: "f",
                                                   probePath: "p", ownedRuntime: true)
            XCTAssertEqual(arguments.contains("--nvme-durable-flush"), enabled)
            XCTAssertEqual(config.wrapperArguments().contains("--nvme-durable-flush"), enabled)
        }
        let ordered = await command(false)
        XCTAssertTrue(ordered.complete, ordered.text)
        XCTAssertEqual(ordered.durableDiskWritesEnabled, false)
        XCTAssertEqual(ordered.changed, false)
        XCTAssertEqual(try Data(contentsOf: file), before)
        let on = await command(true)
        XCTAssertEqual(on.exitStatus, 0, on.text)
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(on)) as? NSDictionary
        XCTAssertEqual(json, ["schema": "bridgevm.app-set-durable-disk-writes.v1", "scope": "saved-configuration",
                              "vmID": id, "durableDiskWritesEnabled": true, "complete": true, "changed": true] as NSDictionary)
        try checkNextBoot(true)
        XCTAssertEqual(try NativeCLISettings(rootURL: root, id: id).durableDiskWritesEnabled, true)
        let same = await command(true)
        XCTAssertTrue(same.complete, same.text)
        XCTAssertEqual(same.changed, false)
        let exit = await Task.detached {
            NativeCLI.run(arguments: ["set-durable-disk-writes", id, "--durable-disk-writes", "off", "--library", root.path])
        }.value
        XCTAssertEqual(exit, 0)
        try checkNextBoot(false)
        XCTAssertFalse(session.config.durableDiskWrites)
        XCTAssertTrue(model.hvfRuntimeDetailSession(for: saved) === session)
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: root, id: id), saved)
    }
}
