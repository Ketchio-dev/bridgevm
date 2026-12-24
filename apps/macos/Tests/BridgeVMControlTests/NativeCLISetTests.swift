import Foundation
import XCTest
@testable import BridgeVMControl

/// Every `bridgevm app set-…` command: its operands, the save through the running app, and its refusals.
@MainActor
final class NativeCLISetTests: XCTestCase {
    private var f: HvfRuntimeSessionStoreFixture!
    private let probe = HvfClipboardSyncProbe()

    override func setUp() async throws {
        f = try HvfRuntimeSessionStoreFixture()
        HvfOpenFilesAtLaunch.resetForTests(); HvfOpenFilesAtLaunch.libraryDidStart()
    }

    override func tearDown() async throws { HvfOpenFilesAtLaunch.resetForTests(); f.clean() }

    private func installedVM(_ id: String = "개발-vm", change: (inout VMConfig) -> Void = { _ in }) throws -> VMConfig {
        var vm = f.config(id)
        vm.virtioDisplayDriverInstalled = true
        vm.memMiB = 5120 // An ordinary Settings step, not one of Create's presets.
        change(&vm)
        f.save(vm)
        let paths = HvfMediaLeaseSession.finalMediaPaths(vm)
        for path in [paths.disk, paths.vars] {
            let url = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: url)
        }
        return vm
    }

    private func send(_ setting: NativeRuntimeSetting, _ vm: VMConfig, _ model: LibraryModel)
        throws -> NativeRuntimeSettingsResponse.Outcome {
        model.setPreference(.init(library: try NativeRuntimeLibraryHandle.open(rootURL: f.root, create: false).identity,
            appInstanceID: "", vmID: vm.slug, savedDigest: try NativeRuntimeConfigurationIdentity.digest(config: vm),
            setting: setting))
    }

    func testEachCommandTakesOneVMAndExactlyItsOwnOption() throws {
        var commands: [([String], NativeRuntimeSetting)] = [
            (["set-resources", "vm", "--cpus", "1", "--memory-mib", "2048"], .resources(cpuCount: 1, memoryMiB: 2048)),
            (["set-command-key", "vm", "--command-key", "mac"], .commandKey("mac")),
            (["set-command-key", "vm", "--command-key", "windows"], .commandKey("windows"))]
        for mode in ["auto"] + HvfGuestResolutionPicker.resolutions {
            commands.append((["set-resolution", "vm", "--resolution", mode], .resolution(mode)))
        }
        for (name, toggle) in [("network", NativeRuntimeSetting.Toggle.network), ("durable-disk-writes", .durableDiskWrites),
                               ("auto-start", .autoStart), ("retina", .retina), ("hardware-cursor", .hardwareCursor)] {
            commands.append((["set-" + name, "vm", "--" + name, "on"], .toggle(toggle, true)))
            commands.append((["set-" + name, "vm", "--" + name, "off"], .toggle(toggle, false)))
        }
        for (args, setting) in commands {
            let parsed = try NativeCLIOptions.parse(arguments: args + ["--json"])
            XCTAssertEqual(parsed.command, .set("vm", setting))
            XCTAssertTrue(parsed.json)
            XCTAssertTrue(try NativeCLIOptions.parse(arguments: [args[0], "--help"]).showHelp)
            let other = args[2] == "--network" ? ["--retina", "on"] : ["--network", "on"]
            let missingValue: [String] = args.dropLast(), otherVM: [String] = [args[0], "../vm"]
            var refused: [[String]] = [Array(args.prefix(2)), missingValue, args + other]
            refused.append(missingValue + ["maybe"])
            refused.append(args + args.suffix(2))
            refused.append(otherVM + args.dropFirst(2))
            refused.append(["start"] + args.dropFirst())
            for bad in refused {
                XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: bad), "Accepted \(bad)")
            }
        }
    }

    func testTheRunningAppSavesOnlyTheRequestedSettingAndRebindsItsSession() async throws {
        let vm = try installedVM(), root = f.root, id = vm.slug, file = f.registration(vm)
        func fields() throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        }
        var expected = try fields()
        expected["futureOption"] = ["keep": true, "nested": [1, 2]] as [String: Any]
        try JSONSerialization.data(withJSONObject: expected).write(to: file)
        func set(_ setting: NativeRuntimeSetting) async -> NativeCLISetPreference {
            await Task.detached { NativeCLISetPreference.run(rootURL: root, id: id, setting: setting) }.value
        }
        let closed = await set(.toggle(.network, false))
        XCTAssertEqual(closed.exitStatus, 1)
        XCTAssertEqual(closed.unavailableReason, "ownerUnavailable")

        let library = try NativeRuntimeLibraryHandle.open(rootURL: root, create: false)
        let owner = try NativeRuntimeOwner(library: library)
        defer { owner.close() }
        let model = f.library(probe: probe), app = UUID().uuidString
        let session = try XCTUnwrap(model.hvfRuntimeDetailSession(for: vm))
        session.guiStartWorker = { _ in XCTFail("Unexpected start"); return .init(result: .refused("No launches")) }
        try NativeRuntimeAppRequestHandlers(appInstanceID: app, library: library.identity,
            validateOwner: owner.validateCurrentOwnership, retainedModel: { model }).serve(owner: owner) { request in
                try await NativeRuntimeAppObservation.response(request, library: library.identity,
                    appInstanceID: app, retainedModel: model)
            }

        // Setting, its JSON fields, and what vm.json holds afterwards; nil when nothing is written.
        typealias Row = (NativeRuntimeSetting, [String: Any], (key: String, value: Any?)?)
        let rows: [Row] = [
            (.toggle(.network, true), ["networkEnabled": true], nil),
            (.toggle(.network, false), ["networkEnabled": false], ("networkEnabled", false)),
            (.toggle(.durableDiskWrites, false), ["durableDiskWritesEnabled": false], nil),
            (.toggle(.durableDiskWrites, true), ["durableDiskWritesEnabled": true], ("durableDiskWritesEnabled", true)),
            (.toggle(.durableDiskWrites, false), ["durableDiskWritesEnabled": false], ("durableDiskWritesEnabled", nil)),
            (.toggle(.autoStart, false), ["startWithBridgeVM": false], nil),
            (.toggle(.autoStart, true), ["startWithBridgeVM": true], ("startWithBridgeVM", true)),
            (.toggle(.autoStart, false), ["startWithBridgeVM": false], ("startWithBridgeVM", false)),
            // Off leaves Windows' own scaling alone until Retina was on once.
            (.toggle(.retina, false), ["retinaEnabled": false], nil),
            (.toggle(.retina, true), ["retinaEnabled": true], ("retinaResolution", true)),
            (.toggle(.retina, false), ["retinaEnabled": false], ("retinaResolution", false)),
            (.toggle(.hardwareCursor, true), ["hardwareCursorEnabled": true], nil),
            (.toggle(.hardwareCursor, false), ["hardwareCursorEnabled": false], ("hardwareCursor", false)),
            (.toggle(.hardwareCursor, true), ["hardwareCursorEnabled": true], ("hardwareCursor", nil)),
            (.resolution("auto"), ["guestResolution": "auto"], nil),
            (.resolution("1920x1080"), ["guestResolution": "1920x1080"], ("guestResolution", "1920x1080")),
            (.resolution("auto"), ["guestResolution": "auto"], ("guestResolution", nil)),
            (.commandKey("mac"), ["commandKeyMode": "mac"], nil),
            (.commandKey("windows"), ["commandKeyMode": "windows"], ("commandKeyMode", "windows")),
            (.commandKey("mac"), ["commandKeyMode": "mac"], ("commandKeyMode", nil)),
            (.resources(cpuCount: vm.hvfCPUs, memoryMiB: 2048), ["cpuCount": vm.hvfCPUs, "memoryMiB": 2048], ("memMiB", 2048)),
        ]
        for (setting, json, written) in rows {
            let before = try Data(contentsOf: file), result = await set(setting)
            XCTAssertEqual(result.exitStatus, 0, result.text)
            let reply = json.merging(["schema": "bridgevm.app-set-\(setting.name).v1", "scope": "saved-configuration",
                "vmID": id.precomposedStringWithCanonicalMapping, "complete": true, "changed": written != nil]) { $1 }
            XCTAssertEqual(try JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as? NSDictionary, reply as NSDictionary)
            if let written { expected[written.key] = written.value } else { XCTAssertEqual(try Data(contentsOf: file), before) }
            var saved = try fields()
            saved["id"] = expected["id"] // APFS may return the folder's name decomposed.
            XCTAssertEqual(saved as NSDictionary, expected as NSDictionary, "\(setting)")
            XCTAssertTrue(model.hvfRuntimeDetailSession(for: vm) === session)
            XCTAssertEqual(session.config.libraryContext?.config, model.latestConfiguration(for: vm))
        }
        XCTAssertEqual(session.config.ramMiB, 2048)
        XCTAssertFalse(session.config.virtioNet)
        XCTAssertFalse(session.hasActiveRuntimeWork)
        let exit = await Task.detached {
            NativeCLI.run(arguments: ["set-network", id, "--network", "on", "--library", root.path])
        }.value
        XCTAssertEqual(exit, 0)
        XCTAssertTrue(session.config.virtioNet)

        let limited = await set(.resources(cpuCount: 1, memoryMiB: 3072)) // Within Settings' range, not a Create choice.
        XCTAssertEqual(limited.exitStatus, 2)
        let limits = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(limited)) as? [String: Any])
        XCTAssertEqual(limits["maximumCPUCount"] as? Int, NativeRuntimeSetting.cpuLimit)
        XCTAssertEqual(limits["memoryChoicesMiB"] as? [Int], CreateVMMemoryOptions.current.choicesMiB)
    }

    func testRefusalsLeaveTheSavedSettingsAlone() throws {
        let vm = try installedVM(), file = f.registration(vm), before = try Data(contentsOf: file)
        let basic = try installedVM("basic") { $0.virtioDisplayDriverInstalled = nil }
        let threeD = try installedVM("three-d") { $0.experimental3DAllowed = true }
        let pending = try installedVM("pending") { $0.installPending = true }
        let model = f.library(probe: probe), session = try XCTUnwrap(model.hvfRuntimeDetailSession(for: vm))
        // On is a no-op here; even that must not be reported while the VM may be in use.
        func check(_ outcome: NativeRuntimeSettingsResponse.Outcome, line: UInt = #line) throws {
            for on in [true, false] { XCTAssertEqual(try send(.toggle(.network, on), vm, model), outcome, line: line) }
            XCTAssertEqual(try Data(contentsOf: file), before, line: line)
        }
        HvfOpenFilesAtLaunch.resetForTests()
        try check(.modelUnavailable)
        HvfOpenFilesAtLaunch.libraryDidStart()
        probe.running = true
        try check(.busy)
        probe.running = false
        session.openSettingsSheets.insert(ObjectIdentifier(self))
        try check(.busy)
        session.openSettingsSheets.removeAll()
        session.connectionState = .booting
        try check(.busy)
        session.connectionState = .stopped
        let state = HvfSuspend.stateURL(bundlePath: vm.bundlePath)
        try Data([1]).write(to: state)
        try check(.suspended)
        try FileManager.default.removeItem(at: state)
        let media = HvfMediaLeaseSession.finalMediaPaths(vm)
        try FileManager.default.removeItem(atPath: media.vars)
        try FileManager.default.createSymbolicLink(atPath: media.vars, withDestinationPath: media.disk)
        try check(.mediaUnavailable)
        try FileManager.default.removeItem(atPath: media.vars)
        try Data([1]).write(to: URL(fileURLWithPath: media.vars))

        XCTAssertEqual(try send(.toggle(.network, false), pending, model), .unsupportedTarget)
        for other in [basic, threeD] { XCTAssertEqual(try send(.toggle(.retina, false), other, model), .unsupportedTarget) }
        XCTAssertEqual(try send(.toggle(.hardwareCursor, true), basic, model), .unsupportedTarget)
        XCTAssertEqual(try send(.toggle(.hardwareCursor, false), threeD, model), .saved)
        let tooMany = max(vm.hvfCPUs, NativeRuntimeSetting.cpuLimit) + 1
        XCTAssertEqual(try send(.resources(cpuCount: tooMany, memoryMiB: 4096), vm, model), .hostResourceLimit)

        XCTAssertEqual(try send(.toggle(.network, false), vm, model), .saved)
        XCTAssertEqual(try send(.toggle(.network, true), vm, model), .configurationChanged,
                       "A stale request must not undo a newer save")
    }

    /// A change made while Windows ran whose save failed at the stop still waits; a CLI save must not drop it.
    func testAChangeStillWaitingFromTheLastRunIsNotOverwritten() throws {
        let vm = try installedVM(), model = f.library(probe: probe)
        let session = try XCTUnwrap(model.hvfRuntimeDetailSession(for: vm))
        session.connectionState = .booting
        XCTAssertNil(session.setStartWithBridgeVM(true))
        session.connectionState = .stopped
        XCTAssertNotNil(HvfHostSettingLiveSave.saveIfStopped(session, publish: { _, _ in .notPublished(CocoaError(.fileWriteOutOfSpace)) }))
        for setting in [NativeRuntimeSetting.toggle(.autoStart, false), .toggle(.autoStart, true), .toggle(.retina, false),
                        .toggle(.hardwareCursor, true), .commandKey("mac")] {
            XCTAssertEqual(try send(setting, vm, model), .pendingSetting)
        }
        XCTAssertTrue(session.startsWithBridgeVM)
        XCTAssertNil(HvfHostSettingLiveSave.saveIfStopped(session))

        let latest = model.latestConfiguration(for: vm)
        session.connectionState = .connected(host: "fixture")
        XCTAssertNil(HvfDisplayDriverFlag.record3D(true, session))
        session.connectionState = .stopped
        XCTAssertNotNil(HvfDisplayDriverFlag.saveIfStopped(session, publish: { _, _ in .notPublished(CocoaError(.fileWriteOutOfSpace)) }))
        XCTAssertEqual(try send(.toggle(.hardwareCursor, true), latest, model), .pendingSetting)
        XCTAssertEqual(try send(.toggle(.retina, true), latest, model), .pendingSetting)
        XCTAssertEqual(try send(.toggle(.retina, false), latest, model), .unchanged)
        XCTAssertNil(HvfDisplayDriverFlag.saveIfStopped(session))
    }

    /// A value this version doesn't know is kept until the user picks one, even if it already acts as the default.
    func testUnrecognizedSavedChoicesAreKeptUntilExplicitlyReplaced() throws {
        var vm = try installedVM { $0.commandKeyMode = "future"; $0.guestResolution = "3840x2160" }
        let model = f.library(probe: probe)
        XCTAssertNil(try NativeCLISettings(rootURL: f.root, id: vm.slug).commandKeyMode)
        for (setting, change) in [(.toggle(.network, false), { $0.networkEnabled = false }),
                                  (.commandKey("mac"), { $0.commandKeyMode = nil }),
                                  (.resolution("auto"), { $0.guestResolution = nil })]
            as [(NativeRuntimeSetting, (inout VMConfig) -> Void)] {
            XCTAssertEqual(try send(setting, vm, model), .saved)
            change(&vm)
            XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: f.root, id: vm.slug), vm)
        }
    }
}
