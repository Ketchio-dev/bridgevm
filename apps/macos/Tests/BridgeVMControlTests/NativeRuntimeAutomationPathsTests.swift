import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class NativeRuntimeAutomationPathsTests: XCTestCase {
    func testStatusComparesFrozenRunnerPathsToTheRetainedRegistration() async throws {
        let f = try HvfOwnedRuntimeControllerTests.Fixture(); defer { f.clean() }
        let root = f.base.root
        let vm = VMConfig(id: "vm", name: "vm", displayName: "VM", backendKind: "hvf-engine",
            bundlePath: root.path + "/private-bundle", runnerPath: "", launchSpecPath: "", handoffPath: "",
            sshKeyPath: "", sshUser: "", leasesPath: "", guestName: "", displayWidth: 1280, displayHeight: 800,
            diskPath: root.path + "/saved-disk.raw")
        let library = LibraryModel(rootURL: root, migrateLegacy: false, initialScan: .init(configs: [vm], issues: []),
            runtimeSessionFactory: { launch in
                HvfEngineSession(config: launch, repoRoot: root, processIsRunning: { _ in XCTFail("Process lookup"); return false })
            }, startsModelsAutomatically: false)
        let session = try XCTUnwrap(library.hvfRuntimeSessions.session(for: vm, libraryRoot: root))
        let standard = session.config, digest = try NativeRuntimeConfigurationIdentity.digest(config: vm)
        let router = NativeRuntimeRequestRouter(library: NativeRuntimeControlTestSupport.library) { request in
            try await NativeRuntimeAppObservation.response(request, library: request.library,
                appInstanceID: NativeRuntimeControlTestSupport.app, retainedModel: library)
        }
        func check(_ expected: Bool?, changed: Bool = false, line: UInt = #line) async throws {
            let request = NativeRuntimeRequest(schema: NativeRuntimeCodec.requestSchema, operation: "status",
                requestID: UUID().uuidString, library: router.library, vmID: vm.slug,
                savedConfiguration: .init(state: .present, digest: changed ? String(repeating: "a", count: 64) : digest))
            let data = try await router.reply(to: NativeRuntimeCodec.encode(request),
                context: .init(deadline: NativeRuntimeTransport.now + 2))
            let response = try NativeRuntimeCodec.decode(NativeRuntimeResponse.self, from: data,
                limit: NativeRuntimeCodec.maximumResponseBytes)
            try NativeRuntimeCodec.validate(response, for: request)
            XCTAssertEqual(response.sessions.first?.configurationMatch, changed ? .different : .same, line: line)
            XCTAssertEqual(response.sessions.first?.standardAutomationPaths, expected, line: line)
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(root.path), line: line)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let entry = try XCTUnwrap((json["sessions"] as? [[String: Any]])?.first)
            XCTAssertEqual(entry["standardAutomationPaths"] as? Bool, expected, line: line)
            if expected == nil { XCTAssertNil(entry["standardAutomationPaths"], line: line) }
        }
        func retainController(_ config: HvfEngineConfig) {
            session.ownedController = HvfOwnedRunController(identity: f.controller.identity, config: config,
                process: f.process, manifestSHA256: String(repeating: "a", count: 64), channel: f.channel,
                guestShutdown: HvfOwnedGuestShutdown(path: config.ctlFilePath))
        }
        session.connectionState = .booting
        session.process = f.process
        session.ownedProcessIdentity = f.controller.identity
        try await check(nil) // legacy process without a controller
        retainController(standard)
        session.config.evidenceDir += "-edited"
        try await check(true)
        session.config = standard
        session.connectionState = .connected(host: "test")
        try await check(true, changed: true)
        var directory = standard
        directory.evidenceDir += "/"
        retainController(directory)
        try await check(true)
        for path in [\HvfEngineConfig.ctlFilePath, \.targetDiskPath, \.uefiVarsPath, \.evidenceDir] {
            var custom = standard
            custom[keyPath: path] += "-advanced"
            retainController(custom) // the editable session still looks standard
            try await check(false)
        }
        let controller = try XCTUnwrap(session.ownedController)
        controller.receive(.message(try f.event("ready", sequence: 1)))
        controller.receive(.message(try f.event("helper-started", sequence: 2)))
        try await check(false)
        controller.receive(.message(try f.event("helper-reaped", sequence: 3)))
        XCTAssertNil(controller.failure)
        try await check(false) // replacement helper not started yet
        session.connectionState = .stopping
        try await check(false)
        session.connectionState = .timedOut
        try await check(false)
        session.connectionState = .stopped
        try await check(nil)
        session.connectionState = .booting
        session.guiStartOperation = HvfGUIStartOperation(configuration: standard)
        try await check(nil)
        session.guiStartOperation = nil
        session.process = Process()
        try await check(nil)
        session.process = f.process
        session.ownedProcessIdentity = .init(token: UUID(), processID: f.process.processIdentifier)
        try await check(nil)
        session.ownedProcessIdentity = controller.identity
        session.attachedToExistingProcess = true
        try await check(nil)
        session.ownedProcessIdentity = nil
        try await check(nil)
        session.attachedToExistingProcess = false
        session.ownedProcessIdentity = controller.identity
        try f.gate.fileHandleForWriting.close()
        f.process.waitUntilExit()
        try await check(nil)
        XCTAssertNil(controller.runnerExit, "Status does not tick the controller")
    }

    func testCodecRejectsAutomationClaimsWithoutAnActiveOwner() throws {
        let saved = NativeRuntimeSavedConfiguration(state: .missing, digest: nil)
        let process = NativeRuntimeProcessObservation(token: UUID().uuidString, processID: 123)
        let digest = String(repeating: "a", count: 64)
        let legacy = NativeRuntimeSessionObservation(ownership: .owned, connectionState: "connected",
            acceptedConfigurationDigest: digest, configurationMatch: .unknown, ownedProcess: process,
            lastOwnedExit: nil, graphicsMode: nil)
        let data = try NativeRuntimeCodec.encode(legacy)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("standardAutomationPaths"))
        XCTAssertEqual(try NativeRuntimeCodec.decode(NativeRuntimeSessionObservation.self, from: data, limit: 8192), legacy)
        var pending = legacy
        pending.pendingStart = true
        let exited = NativeRuntimeSessionObservation(ownership: .owned, connectionState: "connected",
            acceptedConfigurationDigest: digest, configurationMatch: .unknown, ownedProcess: process,
            lastOwnedExit: .init(process: process, reason: "exit", status: 0), graphicsMode: nil)
        let attached = NativeRuntimeSessionObservation(ownership: .attachedObservation, connectionState: "connected",
            acceptedConfigurationDigest: digest, configurationMatch: .unknown, ownedProcess: nil,
            lastOwnedExit: nil, graphicsMode: nil)
        let unbound = NativeRuntimeSessionObservation(ownership: .owned, connectionState: "connected",
            acceptedConfigurationDigest: nil, configurationMatch: .unknown, ownedProcess: process,
            lastOwnedExit: nil, graphicsMode: nil)
        for var claim in [pending, exited, attached, unbound] {
            try NativeRuntimeCodec.validate(claim, saved: saved)
            for value in [true, false] {
                claim.standardAutomationPaths = value
                XCTAssertThrowsError(try NativeRuntimeCodec.validate(claim, saved: saved))
            }
        }
    }
}
