import Foundation
import XCTest
@testable import BridgeVMControl

/// `bridgevm app set`: its operands, the save through the running app, and its refusals.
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
        throws -> NativeRuntimeSettingOutcome {
        model.setPreference(vmID: vm.slug, savedDigest: try NativeRuntimeConfigurationIdentity.digest(config: vm), setting)
    }

    // The owner handles CLI requests on the main actor. The client must wait off it.
    private func runCLI(_ setting: NativeRuntimeSetting, root: URL, id: String) async -> NativeCLISetPreference {
        await Task.detached { NativeCLISetPreference.run(rootURL: root, id: id, setting: setting) }.value
    }

    func testSetTakesOneVMAndOneSetting() throws {
        var commands: [([String], NativeRuntimeSetting)] = [
            (["cpus=1", "memory-mib=2048"], .resources(cpuCount: 1, memoryMiB: 2048)),
            (["installer-iso=none"], .installerISO(nil)),
            (["port-forwards=8080:80,2222:22"], .portForwards("8080:80, 2222:22")),
            (["port-forwards=none"], .portForwards(nil)),
            (["command-key=mac"], .commandKey("mac")), (["command-key=windows"], .commandKey("windows"))]
        for mode in ["auto"] + HvfGuestResolutionPicker.resolutions { commands.append((["resolution=" + mode], .resolution(mode))) }
        for (name, toggle) in [("network", NativeRuntimeSetting.Toggle.network), ("durable-disk-writes", .durableDiskWrites),
                               ("nested-virtualization", .nestedVirtualization),
                               ("auto-start", .autoStart), ("retina", .retina), ("hardware-cursor", .hardwareCursor)] {
            commands.append(([name + "=on"], .toggle(toggle, true)))
            commands.append(([name + "=off"], .toggle(toggle, false)))
        }
        for (values, setting) in commands {
            let parsed = try NativeCLIOptions.parse(arguments: ["set", "vm", "--json"] + values)
            XCTAssertEqual(parsed.command, .set("vm", setting))
            XCTAssertTrue(parsed.json)
            let other = values == ["network=on"] ? "retina=on" : "network=on"
            let prefixes: [[String]] = [["set"], ["set", "../vm"], ["start", "vm"], ["set", "vm", other], ["set", "vm", values[values.count - 1]]]
            for bad in [["set", "vm"]] + prefixes.map({ $0 + values }) {
                XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: bad), "Accepted \(bad)")
            }
        }
        for bad in ["port-forwards=, ", "port-forwards=80:80", "port-forwards=8000:65536", "port-forwards=5000:2,5000:3",
                    "port-forwards=8080:0", "port-forwards=0.0.0.0:2222:22", "network", "network=", "network=auto", "retina=true", "command-key=Mac", "resolution=1600x900", "cpus=2", "other=on"] {
            XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: ["set", "vm", bad]), "Accepted \(bad)")
        }
    }

    func testRenamePreservesTheRegistrationAndGuestIdentityAcrossUnicodeEdits() async throws {
        let vm = try installedVM(), root = f.root, id = vm.slug
        let model = f.library(probe: probe)
        let session = try XCTUnwrap(model.hvfRuntimeDetailSession(for: vm))
        let owner = try NativeRuntimeControlTestSupport.owner(model)
        defer { owner.close() }
        let title = "개발 = 2 / Work"
        let file = f.registration(vm)
        for bad in ["", "   ", "x\ny", String(repeating: "a", count: VMLibrary.maximumVMNameCharacters + 1)] {
            XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: ["set", id, "name=" + bad]))
        }
        let before = try Data(contentsOf: file)
        XCTAssertEqual(try send(.name("x\ny"), vm, model), .saveRefused, "the owner validates the received name too")
        XCTAssertEqual(try Data(contentsOf: file), before)
        for spelling in [title, title.decomposedStringWithCanonicalMapping] {
            let parsed = try NativeCLIOptions.parse(arguments: ["set", id, "name= " + spelling + " "])
            guard case let .set(_, setting) = parsed.command else { return XCTFail("expected set") }
            let result = await runCLI(setting, root: root, id: id)
            XCTAssertEqual(result.changed, true, result.text)
            XCTAssertTrue(result.text.contains(id), result.text)
            let saved = try NativeLibraryReader.readConfig(rootURL: root, id: id)
            var expected = vm
            expected.name = spelling; expected.displayName = spelling
            XCTAssertEqual(saved, expected)
            XCTAssertEqual(Array(saved.name.utf8), Array(spelling.utf8))
            XCTAssertEqual(Array(saved.displayName.utf8), Array(spelling.utf8))
            XCTAssertEqual(Array(try XCTUnwrap(session.config.libraryContext).config.name.utf8), Array(spelling.utf8))
            let bytes = try Data(contentsOf: file)
            let repeated = await runCLI(setting, root: root, id: id)
            XCTAssertEqual(repeated.changed, false, repeated.text)
            XCTAssertEqual(try Data(contentsOf: file), bytes)
        }
        XCTAssertEqual(try send(.name("stale"), vm, model), .configurationChanged)
    }

    func testTheRunningAppSavesOnlyTheRequestedSettingAndRebindsItsSession() async throws {
        let vm = try installedVM(), root = f.root, id = vm.slug, file = f.registration(vm)
        func fields() throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        }
        var expected = try fields()
        expected["futureOption"] = ["keep": true, "nested": [1, 2]] as [String: Any]
        try JSONSerialization.data(withJSONObject: expected).write(to: file)
        let closed = await runCLI(.toggle(.network, false), root: root, id: id)
        XCTAssertEqual(closed.exitStatus, 1)
        XCTAssertEqual(closed.unavailableReason, "ownerUnavailable")

        let model = f.library(probe: probe)
        let session = try XCTUnwrap(model.hvfRuntimeDetailSession(for: vm))
        session.guiStartWorker = { _ in XCTFail("Unexpected start"); return .init(result: .refused("No launches")) }
        let owner = try NativeRuntimeControlTestSupport.owner(model)
        defer { owner.close() }

        // Setting, and what vm.json holds afterwards; nil when nothing is written.
        typealias Row = (NativeRuntimeSetting, (key: String, value: Any?)?)
        let rows: [Row] = [
            (.toggle(.network, true), nil),
            (.toggle(.network, false), ("networkEnabled", false)),
            (.portForwards("2222:22, 8080:80"), ("portForwards", "2222:22, 8080:80")),
            (.portForwards("2222:22,8080:80"), nil),
            (.portForwards("9090:90"), ("portForwards", "9090:90")),
            (.portForwards(nil), ("portForwards", nil)),
            (.toggle(.durableDiskWrites, false), nil),
            (.toggle(.durableDiskWrites, true), ("durableDiskWritesEnabled", true)),
            (.toggle(.durableDiskWrites, false), ("durableDiskWritesEnabled", nil)),
            (.toggle(.autoStart, false), nil),
            (.toggle(.autoStart, true), ("startWithBridgeVM", true)),
            (.toggle(.autoStart, false), ("startWithBridgeVM", false)),
            // Off leaves Windows' own scaling alone until Retina was on once.
            (.toggle(.retina, false), nil),
            (.toggle(.retina, true), ("retinaResolution", true)),
            (.toggle(.retina, false), ("retinaResolution", false)),
            (.toggle(.hardwareCursor, true), nil),
            (.toggle(.hardwareCursor, false), ("hardwareCursor", false)),
            (.toggle(.hardwareCursor, true), ("hardwareCursor", nil)),
            (.resolution("auto"), nil),
            (.resolution("1920x1080"), ("guestResolution", "1920x1080")),
            (.resolution("auto"), ("guestResolution", nil)),
            (.commandKey("mac"), nil),
            (.commandKey("windows"), ("commandKeyMode", "windows")),
            (.commandKey("mac"), ("commandKeyMode", nil)),
            (.resources(cpuCount: vm.hvfCPUs, memoryMiB: 2048), ("memMiB", 2048)),
        ]
        for (setting, written) in rows {
            let before = try Data(contentsOf: file), result = await runCLI(setting, root: root, id: id)
            XCTAssertEqual(result.exitStatus, 0, result.text)
            let reply = ["schema": "bridgevm.app-set.v1", "vmID": id.precomposedStringWithCanonicalMapping, "complete": true,
                         "changed": written != nil] as [String: Any]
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
            NativeCLI.run(arguments: ["set", id, "network=on", "--library", root.path])
        }.value
        XCTAssertEqual(exit, 0)
        XCTAssertTrue(session.config.virtioNet)

        // Within Settings' range, not a Create choice.
        let limited = await runCLI(.resources(cpuCount: 1, memoryMiB: 3072), root: root, id: id)
        XCTAssertEqual(limited.exitStatus, 2)
        let limits = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(limited)) as? [String: Any])
        XCTAssertEqual(limits["maximumCPUCount"] as? Int, NativeRuntimeSetting.cpuLimit)
        XCTAssertEqual(limits["memoryChoicesMiB"] as? [Int], CreateVMMemoryOptions.current.choicesMiB)
    }

    func testSetFindsANewRegistrationWithoutManualRefresh() async throws {
        let model = f.library(probe: probe), root = f.root
        let owner = try NativeRuntimeControlTestSupport.owner(model)
        defer { owner.close() }
        let vm = try installedVM("imported")
        HvfOpenFilesAtLaunch.resetForTests()
        XCTAssertEqual(try send(.toggle(.network, false), vm, model), .modelUnavailable)
        XCTAssertTrue(model.vms.isEmpty)
        HvfOpenFilesAtLaunch.libraryDidStart()

        let result = await runCLI(.toggle(.network, false), root: root, id: vm.slug)
        XCTAssertEqual(result.changed, true, result.text)
        let saved = try NativeLibraryReader.readConfig(rootURL: root, id: vm.slug)
        XCTAssertEqual(saved.networkEnabled, false)
        XCTAssertEqual(model.vms, [saved])
    }

    func testSetStillRefusesAnExistingRegistrationChangedOutsideTheApp() throws {
        let vm = try installedVM(), model = f.library(probe: probe)
        var changed = vm
        changed.memMiB = 4096
        f.save(changed)
        for request in [vm, changed] {
            XCTAssertEqual(try send(.toggle(.network, false), request, model), .configurationChanged)
        }
        XCTAssertEqual(model.vms, [vm])
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: f.root, id: vm.slug), changed)
    }

    func testOnlyStoppedLinuxCanDetachAnInstallerEvenWhenTheISOIsMissing() throws {
        let missing = f.root.appendingPathComponent("missing.iso").path
        let windows = try installedVM("windows") { $0.isoPath = missing }
        let linux = try installedVM("linux") { $0.bootMode = HvfLinuxGuest.bootMode; $0.isoPath = missing }
        let model = f.library(probe: probe), file = f.registration(linux)
        let before = try Data(contentsOf: file)
        for path in [nil, missing] {
            XCTAssertEqual(try send(.installerISO(path), windows, model), .unsupportedTarget)
        }
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: f.root, id: windows.slug), windows)
        let detach = NativeRuntimeSetting.installerISO(nil)
        probe.running = true
        XCTAssertEqual(try send(detach, linux, model), .busy)
        probe.running = false
        let state = HvfSuspend.stateURL(bundlePath: linux.bundlePath)
        try Data([1]).write(to: state)
        XCTAssertEqual(try send(detach, linux, model), .suspended)
        try FileManager.default.removeItem(at: state)
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertEqual(try send(detach, linux, model), .saved)
        XCTAssertEqual(try send(detach, linux, model), .configurationChanged)
        var expected = linux
        expected.isoPath = nil
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: f.root, id: linux.slug), expected)
        XCTAssertEqual(try send(detach, expected, model), .unchanged)
    }

    func testOnlyLinuxCanEnableKVMThroughTheCLI() throws {
        let windows = try installedVM()
        let linux = try installedVM("linux") { $0.bootMode = HvfLinuxGuest.bootMode }
        let model = f.library(probe: probe)
        let setting = NativeRuntimeSetting.toggle(.nestedVirtualization, true)
        XCTAssertEqual(try send(setting, windows, model), .unsupportedTarget)
        XCTAssertEqual(try send(setting, linux, model), .saved)
        let saved = try NativeLibraryReader.readConfig(rootURL: f.root, id: linux.slug)
        XCTAssertEqual(saved.nestedVirtualizationEnabled, true)
        XCTAssertEqual(try send(.toggle(.nestedVirtualization, false), saved, model), .saved)
        XCTAssertNil(try NativeLibraryReader.readConfig(rootURL: f.root, id: linux.slug).nestedVirtualizationEnabled)
    }

    func testLinuxCanSetStartupResolutionButCannotEnableRetina() throws {
        let vm = try installedVM("fedora") {
            $0.bootMode = HvfLinuxGuest.bootMode
            $0.virtioDisplayDriverInstalled = nil
        }
        let model = f.library(probe: probe)
        let session = try XCTUnwrap(model.hvfRuntimeDetailSession(for: vm))
        XCTAssertFalse(session.config.offersRetinaResolution)
        XCTAssertEqual(try send(.toggle(.retina, true), vm, model), .unsupportedTarget)
        XCTAssertNil(model.latestConfiguration(for: vm).retinaResolution)
        XCTAssertEqual(try send(.resolution("1920x1080"), vm, model), .saved)
        XCTAssertEqual(session.config.guestResolution, "1920x1080")
    }

    func testLinuxCanTurnOffAPreviouslySavedRetinaChoice() throws {
        let vm = try installedVM("fedora") {
            $0.bootMode = HvfLinuxGuest.bootMode
            $0.virtioDisplayDriverInstalled = nil
            $0.retinaResolution = true
        }
        let model = f.library(probe: probe)
        XCTAssertEqual(try send(.toggle(.retina, false), vm, model), .saved)
        XCTAssertEqual(model.latestConfiguration(for: vm).retinaResolution, false)
    }

    func testRefusalsLeaveTheSavedSettingsAlone() throws {
        let vm = try installedVM(), file = f.registration(vm), before = try Data(contentsOf: file)
        let basic = try installedVM("basic") { $0.virtioDisplayDriverInstalled = nil }
        let threeD = try installedVM("three-d") { $0.experimental3DAllowed = true }
        let pending = try installedVM("pending") { $0.installPending = true }
        let model = f.library(probe: probe), session = try XCTUnwrap(model.hvfRuntimeDetailSession(for: vm))
        // On is a no-op here; even that must not be reported while the VM may be in use.
        func check(_ outcome: NativeRuntimeSettingOutcome, line: UInt = #line) throws {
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

    /// Otherwise a VM that starts with BridgeVM fails at every launch until its drive is back.
    func testAutoStartAndNameAreSavedWhileTheDriveIsAway() throws {
        let vm = try installedVM { $0.startWithBridgeVM = true }, model = f.library(probe: probe)
        try FileManager.default.removeItem(atPath: vm.bundlePath)
        XCTAssertEqual(try send(.toggle(.network, false), vm, model), .mediaUnavailable)
        XCTAssertEqual(try send(.toggle(.autoStart, false), vm, model), .saved)
        XCTAssertEqual(try send(.name("Away"), model.latestConfiguration(for: vm), model), .saved)
        let saved = try NativeLibraryReader.readConfig(rootURL: f.root, id: vm.slug)
        XCTAssertEqual(saved.startWithBridgeVM, false)
        XCTAssertEqual(saved.name, "Away")
        XCTAssertFalse(FileManager.default.fileExists(atPath: vm.bundlePath))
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
                        .toggle(.hardwareCursor, true), .commandKey("mac"), .portForwards(nil)] {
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

    func testLinuxPortForwardSaveUsesTheSameOwnerChecksAndBindsOnlyAtNextStart() throws {
        let vm = try installedVM("linux") { $0.bootMode = HvfLinuxGuest.bootMode; $0.portForwards = "2222:22" }
        let model = f.library(probe: probe)
        let session = try XCTUnwrap(model.hvfRuntimeDetailSession(for: vm))
        let original = try Data(contentsOf: f.registration(vm))
        for bad in ["", " , ", "80:80", "2222:22,2222:23", "2222:0", "8080:80,bad"] {
            XCTAssertEqual(try send(.portForwards(bad), vm, model), .saveRefused)
        }
        session.connectionState = .booting
        XCTAssertEqual(try send(.portForwards(nil), vm, model), .busy)
        session.connectionState = .stopped
        XCTAssertEqual(try Data(contentsOf: f.registration(vm)), original)
        XCTAssertEqual(try send(.portForwards("8080:80"), vm, model), .saved)
        XCTAssertEqual(session.config.portForwards, [.init(host: 8080, guest: 80)])
        XCTAssertEqual(try send(.portForwards(nil), vm, model), .configurationChanged)
        XCTAssertEqual(try NativeCLISettings(rootURL: f.root, id: vm.slug).portForwardCount, 1)
        XCTAssertEqual(try send(.portForwards(nil), model.latestConfiguration(for: vm), model), .saved)
        XCTAssertTrue(session.config.portForwards.isEmpty)
        XCTAssertNil(model.latestConfiguration(for: vm).portForwards)
    }

    func testDriverAdmissionFollowsTheSessionOrTheRegistrationAfterReplacement() throws {
        let vm = try installedVM(), model = f.library(probe: probe)
        let session = try XCTUnwrap(model.hvfRuntimeDetailSession(for: vm))
        session.connectionState = .connected(host: "fixture")
        HvfDisplayDriverFlag.record3D(true, session)
        probe.running = true
        session.markStopped()
        probe.running = false
        XCTAssertEqual(try send(.toggle(.retina, true), vm, model), .pendingSetting)
        try f.removeRegistration(vm)
        model.reload()
        let replacement = try installedVM { $0.bundlePath = f.root.appendingPathComponent("other-bundle").path }
        model.reload()
        XCTAssertEqual(try send(.toggle(.retina, true), replacement, model), .saved)

        let waiting = try installedVM("waiting") { $0.waitingDisplayDriver = .init(use3D: true) }
        XCTAssertNil(model.hvfRuntimeSessions.existingSession(for: waiting))
        XCTAssertEqual(try send(.toggle(.hardwareCursor, true), waiting, model), .pendingSetting)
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
