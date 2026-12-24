import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class NativeCLISetResourcesTests: XCTestCase {
    func testBothOptionsRequiredOnlyForSetResources() throws {
        let args = ["--library", "/synthetic", "set-resources", "개발-vm", "--memory-mib", "2048", "--json", "--cpus", "1"]
        let parsed = try NativeCLIOptions.parse(arguments: args)
        XCTAssertEqual(parsed.command, .setResources("개발-vm", cpuCount: 1, memoryMiB: 2048))
        XCTAssertTrue(parsed.json)
        XCTAssertTrue(try NativeCLIOptions.parse(arguments: ["set-resources", "--help"]).showHelp)
        for invalid in [["set-resources", "vm", "--cpus", "1"], ["set-resources", "vm", "--memory-mib", "2048"],
                        ["settings", "vm", "--cpus", "1", "--memory-mib", "2048"], args + ["--cpus", "2"]] {
            XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: invalid))
        }
    }

    func testOnlyTheOwnerSavesAndRebindsTheExistingStoppedSession() async throws {
        let f = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { f.clean() }
        var saved = f.config("개발-vm"); saved.networkEnabled = false
        saved.memMiB = 5120 // Ordinary Settings step, not one of Create’s presets.
        f.save(saved)
        let file = f.registration(saved), paths = HvfMediaLeaseSession.finalMediaPaths(saved)
        for path in [paths.disk, paths.vars] {
            let url = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: url)
        }
        func fields() throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        }
        var expected = try fields()
        expected["futureOption"] = ["keep": true, "nested": [1, 2]] as [String: Any]
        try JSONSerialization.data(withJSONObject: expected).write(to: file)
        let before = try Data(contentsOf: file)
        let root = f.root, id = saved.slug
        func command(_ memory: Int = 2048) async -> NativeCLISetPreference {
            await Task.detached {
                NativeCLISetPreference.run(rootURL: root, id: id, cpuCount: 1, memoryMiB: memory)
            }.value
        }
        let unavailable = await command()
        XCTAssertEqual(unavailable.exitStatus, 1)
        XCTAssertEqual(unavailable.changed, false)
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
        // Bypass the CLI parser, not the owner's checks. No mutation on a stale request or host limit.
        let digest = try NativeRuntimeConfigurationIdentity.digest(config: saved)
        func send(cpu: Int, expectedDigest: String) async throws -> NativeRuntimeSettingsResponse.Outcome {
            let request = NativeRuntimeSettingsRequest(schema: .resources,
                requestID: UUID().uuidString, library: library.identity, appInstanceID: instance, vmID: id,
                savedDigest: expectedDigest, cpuCount: cpu, memoryMiB: 4096, networkEnabled: nil, durableDiskWritesEnabled: nil, startWithBridgeVM: nil, guestResolution: nil, commandKeyMode: nil,
                retinaEnabled: nil, hardwareCursorEnabled: nil)
            return try await Task.detached {
                try NativeRuntimeClientExchange.perform(rootURL: root, identity: request.library,
                    bytes: NativeRuntimeCodec.encode(request)) {
                    try JSONDecoder().decode(NativeRuntimeSettingsResponse.self, from: $0).outcome
                }
            }.value
        }
        // On a three-core runner activeProcessorCount + 1 is the existing default (4),
        // which is allowed to remain unchanged even when above the host's Create limit.
        let tooMany = max(saved.hvfCPUs, NativeRuntimeSettingsRequest.cpuLimit) + 1
        let excessive = try await send(cpu: tooMany, expectedDigest: digest)
        XCTAssertEqual(excessive, .hostResourceLimit)
        XCTAssertEqual(try Data(contentsOf: file), before)
        let session = try XCTUnwrap(model.hvfRuntimeDetailSession(for: saved))
        let cpuOnly = await command(5120)
        XCTAssertTrue(cpuOnly.complete, cpuOnly.text)
        XCTAssertEqual(cpuOnly.changed, true)
        XCTAssertEqual(try fields()["memMiB"] as? Int, 5120)
        let noOp = await command(5120)
        XCTAssertTrue(noOp.complete)
        XCTAssertEqual(noOp.changed, false)
        let result = await command()
        XCTAssertTrue(result.complete, result.text)
        XCTAssertEqual(result.changed, true)
        expected["cpuCount"] = 1; expected["memMiB"] = 2048
        var actual = try fields()
        // Settings writes the directory spelling, which APFS may return decomposed.
        XCTAssertEqual(actual.removeValue(forKey: "id") as? String, expected.removeValue(forKey: "id") as? String)
        XCTAssertEqual(NSDictionary(dictionary: actual), NSDictionary(dictionary: expected))
        XCTAssertEqual(Array(result.vmID.utf8), Array(id.precomposedStringWithCanonicalMapping.utf8))
        XCTAssertTrue(model.hvfRuntimeDetailSession(for: saved) === session)
        XCTAssertEqual(session.config.smpCpus, 1)
        XCTAssertEqual(session.config.ramMiB, 2048)
        XCTAssertEqual(model.latestConfiguration(for: saved).memMiB, 2048)
        let committed = try Data(contentsOf: file)
        // The previous request must not overwrite a newer save, even on the same owner.
        let replay = try await send(cpu: 1, expectedDigest: digest)
        XCTAssertEqual(replay, .configurationChanged)
        let same = await command()
        XCTAssertTrue(same.complete)
        XCTAssertEqual(same.changed, false)

        session.openSettingsSheets.insert(ObjectIdentifier(self))
        let editing = await command(4096)
        XCTAssertEqual(editing.unavailableReason, "busy")
        session.openSettingsSheets.remove(ObjectIdentifier(self))
        session.connectionState = .booting
        let busy = await command(4096)
        XCTAssertEqual(busy.unavailableReason, "busy")
        session.connectionState = .stopped
        probe.running = true
        let external = await command(4096)
        XCTAssertFalse(external.complete)
        probe.running = false
        let state = HvfSuspend.stateURL(bundlePath: saved.bundlePath)
        try Data([1]).write(to: state)
        let suspended = await command(4096)
        XCTAssertEqual(suspended.unavailableReason, "suspended")
        try FileManager.default.removeItem(at: state)
        try FileManager.default.removeItem(atPath: paths.disk)
        let missing = await command(4096)
        XCTAssertEqual(missing.unavailableReason, "mediaUnavailable")
        try Data([1]).write(to: URL(fileURLWithPath: paths.disk))
        let invalid = await command(3072) // Within the Settings range, but not a Create choice.
        XCTAssertEqual(invalid.exitStatus, 2)
        XCTAssertEqual(invalid.unavailableReason, "hostResourceLimit")
        func json(_ reply: NativeCLISetPreference) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(reply)) as? [String: Any])
        }
        let limits = try json(invalid)
        XCTAssertEqual(limits["maximumCPUCount"] as? Int, NativeRuntimeSettingsRequest.cpuLimit)
        XCTAssertEqual(limits["memoryChoicesMiB"] as? [Int], CreateVMMemoryOptions.current.choicesMiB)
        XCTAssertEqual(limits["memoryMiB"] as? Int, 3072, "Keep the requested value, not a suggested replacement")
        for reply in [result, same, unavailable, busy, suspended] {
            let fields = try json(reply)
            XCTAssertNil(fields["maximumCPUCount"])
            XCTAssertNil(fields["memoryChoicesMiB"])
        }
        XCTAssertEqual(try Data(contentsOf: file), committed)

        // A legacy registration with no id gets the directory's ID on the next Settings save.
        try JSONSerialization.data(withJSONObject: expected).write(to: file)
        let changed = await command(4096)
        XCTAssertTrue(changed.complete, changed.text)
        let legacy = try fields()
        XCTAssertEqual(legacy["id"] as? String, id)
        XCTAssertEqual(legacy["memMiB"] as? Int, 4096)
        XCTAssertEqual(legacy["networkEnabled"] as? Bool, false)
        var edited = legacy
        edited["networkEnabled"] = true
        let other = try JSONSerialization.data(withJSONObject: edited)
        try other.write(to: file)
        let stale = await command(2048)
        XCTAssertEqual(stale.unavailableReason, "configurationChanged")
        XCTAssertEqual(try Data(contentsOf: file), other)
        edited["backendKind"] = "unsupported"
        let unsupported = try JSONSerialization.data(withJSONObject: edited)
        try unsupported.write(to: file)
        model.reload()
        let refused = await command()
        XCTAssertEqual(refused.unavailableReason, "unsupportedTarget")
        XCTAssertEqual(try Data(contentsOf: file), unsupported)
    }
}
