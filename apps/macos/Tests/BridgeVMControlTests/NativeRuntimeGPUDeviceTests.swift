import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class NativeRuntimeGPUDeviceTests: XCTestCase {
    private let shape = "BridgeVM device shape:"
    private let disabled = "  virtio-gpu-pci: disabled"
    private let gpu = "  virtio-gpu-pci: 00:05.0 vendor=0x1af4 device=0x1050 class=0x038000 bar1_msix_size=0x1000 bar4_modern_mmio_size=0x4000"

    func testOnlyWholePrimaryRowsInTheStartupBlockCount() {
        func observed(_ lines: String...) -> Bool? {
            var device = HvfDeviceShape()
            for event in BvAgentEvent.parse(lines: lines) { device.consume(event) }
            return device.virtioGPUDevicePresent
        }
        XCTAssertEqual(observed(shape, gpu.replacingOccurrences(of: "1050", with: "10f7")), true)
        XCTAssertNil(observed(disabled))
        XCTAssertNil(observed(shape, disabled + " extra"))
        XCTAssertNil(observed(shape, gpu + " extra"))
        XCTAssertNil(observed(shape, gpu.replacingOccurrences(of: "00:05.0", with: "00:06.0")))
        XCTAssertNil(observed(shape, disabled, gpu))
        XCTAssertNil(observed(shape, "end of block", disabled))
        XCTAssertNil(observed("BVAGENT SERVICE start t=1", shape, gpu))
    }

    func testOnlyTheLiveHelpersPrimaryDeviceShapeReachesStatus() throws {
        let f = try HvfOwnedRuntimeControllerTests.Fixture(inputFile: true); defer { f.clean() }
        let session = f.base.session()
        session.sleepPrevention = ControlAppPower(api: ControlSystemPowerAssertion(), enabled: false)
        session.freeSpace = { _ in nil }
        session.connectionState = .booting
        let library = LibraryModel(rootURL: f.base.root, migrateLegacy: false, initialScan: .init(configs: [], issues: []),
            runtimeSessionFactory: { _ in session }, startsModelsAutomatically: false)
        let vm = VMConfig(id: "vm", name: "vm", displayName: "VM", backendKind: "hvf-engine",
            bundlePath: f.base.root.path, runnerPath: "", launchSpecPath: "", handoffPath: "", sshKeyPath: "",
            sshUser: "", leasesPath: "", guestName: "", displayWidth: 1280, displayHeight: 800)
        XCTAssertTrue(library.hvfRuntimeSessions.session(for: vm, libraryRoot: f.base.root) === session)
        session.process = f.process
        session.ownedProcessIdentity = f.controller.identity
        session.ownedController = f.controller
        f.controller.receive(.message(try f.event("ready", sequence: 1)))
        let file = session.config.runLogURL
        try Data().write(to: file)
        let writer = try FileHandle(forWritingTo: file); defer { try? writer.close() }
        func poll(_ lines: String...) throws {
            try writer.write(contentsOf: Data((lines.joined(separator: "\r\n") + "\r\n").utf8))
            session.poll()
        }
        func check(_ present: Bool?, line: UInt = #line) throws {
            let status = try XCTUnwrap(library.runtimeObservations(slug: vm.slug, requestedConfigurationIdentity: nil).first)
            try NativeRuntimeCodec.validate(status, saved: .init(state: .missing, digest: nil))
            let bytes = try NativeRuntimeCodec.encode(status)
            XCTAssertEqual(try NativeRuntimeCodec.decode(NativeRuntimeSessionObservation.self, from: bytes, limit: 8192), status)
            let row = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual(row["virtioGPUDevicePresent"] as? Bool, present, line: line)
            if present == nil { XCTAssertNil(row["virtioGPUDevicePresent"], line: line) }
            XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("0x1af4"))
        }
        try poll("BVAGENT CMD fixture exit=0", shape)
        try poll(disabled, "BVAGENT END fixture", "| " + shape, "| " + gpu, "guest " + disabled)
        try check(nil)
        f.controller.receive(.message(try f.event("helper-started", sequence: 2)))
        try check(nil)
        try poll(shape, "  virtio-net-pci: disabled")
        try check(nil)
        try poll(disabled)
        XCTAssertTrue(session.events.contains(.unknown(disabled)), "The real log route preserves indentation")
        try check(false)
        try poll("PSCI SYSTEM_RESET: reboot 1/3")
        try check(false)
        f.controller.receive(.message(try f.event("helper-reaped", sequence: 3)))
        try check(nil)
        f.controller.receive(.message(try f.decoded("childStarted", sequence: 4,
            "\"child\":{\"generation\":1,\"pid\":1236,\"role\":\"helper\"}")))
        try check(nil) // Runner ahead of the log.
        try poll(HvfGuestResetRecord.processRecreation)
        try check(nil)
        try poll(shape, gpu, "  tpm2-tis: disabled", "virtio-gpu: 3D graphics could not start (failed); using the standard display")
        XCTAssertTrue(session.events.contains(.unknown(gpu)))
        try check(true)
        session.attachedToExistingProcess = true
        try check(nil)
        session.attachedToExistingProcess = false
        session.ownedProcessIdentity = .init(token: UUID(), processID: f.process.processIdentifier)
        try check(nil)
        session.ownedProcessIdentity = f.controller.identity
        try poll(HvfGuestResetRecord.processRecreation, shape, disabled)
        try check(nil) // Log ahead of the runner.
        f.controller.receive(.message(try f.decoded("childReaped", sequence: 5,
            "\"child\":{\"generation\":1,\"pid\":1236,\"role\":\"helper\",\"reason\":\"exit\",\"status\":42}")))
        f.controller.receive(.message(try f.decoded("childStarted", sequence: 6,
            "\"child\":{\"generation\":2,\"pid\":1236,\"role\":\"helper\"}")))
        try check(false)
    }

    func testAnAttachmentCannotClaimEitherDeviceState() throws {
        var session = NativeRuntimeSessionObservation(ownership: .attachedObservation, connectionState: "connected",
            acceptedConfigurationDigest: nil, configurationMatch: .unknown, ownedProcess: nil, lastOwnedExit: nil, graphicsMode: .unverified)
        let saved = NativeRuntimeSavedConfiguration(state: .missing, digest: nil)
        try NativeRuntimeCodec.validate(session, saved: saved)
        for value in [false, true] {
            session.virtioGPUDevicePresent = value
            XCTAssertThrowsError(try NativeRuntimeCodec.validate(session, saved: saved))
        }
    }
}
