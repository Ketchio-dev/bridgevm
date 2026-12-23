import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class NativeRuntimeGraphicsStatusTests: XCTestCase {
    func testOwnedExperimentalLaunchReportsFrozenPolicy() throws {
        let f = try HvfRuntimeRetainedControlFixture()
        defer { f.clean() }
        var config = f.work.config()
        config.experimental3DAllowed = true
        f.work.save(config)
        let library = f.work.library(), session = try f.work.runtime(config, in: library)
        session.ownedProcessIdentity = .init(token: UUID(), processID: 42)
        let value = try XCTUnwrap(library.runtimeObservations(
            slug: config.slug, requestedConfigurationIdentity: nil).first)
        XCTAssertEqual(value.ownership, .owned)
        XCTAssertEqual(value.graphicsMode, .experimental3D)
    }

    func testOwnedRendererDetailSurvivesStatusEncodingWithoutChangingThe3DMode() throws {
        let f = try HvfRuntimeRetainedControlFixture(); defer { f.clean() }
        let child = try HvfOwnedRuntimeControllerTests.Fixture(); defer { child.clean() }
        var config = f.work.config(); config.experimental3DAllowed = true
        f.work.save(config)
        let library = f.work.library(), session = try f.work.runtime(config, in: library)
        let identity = child.controller.identity
        session.ownedProcessIdentity = identity
        session.ownedController = HvfOwnedRunController(identity: identity, config: session.config, process: child.process,
            manifestSHA256: String(repeating: "a", count: 64), channel: child.channel,
            guestShutdown: HvfOwnedGuestShutdown(path: session.config.ctlFilePath, queue: DispatchQueue(label: "3d-status")), now: { 100 })
        func status() throws -> NativeRuntimeSessionObservation {
            let value = try XCTUnwrap(library.runtimeObservations(slug: config.slug, requestedConfigurationIdentity: nil).first)
            try NativeRuntimeCodec.validate(value, saved: .init(state: .missing, digest: nil))
            return try NativeRuntimeCodec.decode(NativeRuntimeSessionObservation.self,
                from: NativeRuntimeCodec.encode(value), limit: 8192)
        }
        let detail = LibraryDashboardDetail(config: config, model: library.model(for: config), library: library)
        func dashboardLabel() throws -> String? {
            let view = LibraryDashboardObservedRuntime(session: session, detail: detail)
            return try XCTUnwrap(view.body as Any as? LibraryDashboardDetail).graphicsLabel
        }
        XCTAssertEqual(try dashboardLabel(), "Experimental 3D requested")
        let pending = try status()
        XCTAssertNil(pending.d3d11ForwardingAdvertised)
        XCTAssertTrue(pending.cliLines.contains("  Graphics: experimental 3D requested"))
        session.handle(.unknown("virtio-gpu: D3D11 forwarding not advertised; Vulkan only"))
        XCTAssertEqual(try dashboardLabel(), "Experimental 3D · Only Vulkan offered to Windows")
        let partial = try status()
        XCTAssertEqual(partial.graphicsMode, .experimental3D)
        XCTAssertEqual(partial.d3d11ForwardingAdvertised, false)
        XCTAssertTrue(partial.cliLines.contains("  Graphics: experimental 3D, only Vulkan offered to Windows"))
        session.handle(.unknown(HvfGuestResetRecord.processRecreation))
        session.handle(.unknown("virtio-gpu: D3D11 forwarding advertised"))
        let advertised = try status()
        XCTAssertEqual(advertised.d3d11ForwardingAdvertised, true)
        XCTAssertTrue(advertised.cliLines.contains("  Graphics: experimental 3D, Direct3D 11 forwarding offered to Windows"))
        let json = try JSONSerialization.jsonObject(with: NativeRuntimeCodec.encode(advertised)) as? [String: Any]
        XCTAssertEqual(json?["d3d11ForwardingAdvertised"] as? Bool, true)
        session.handle(.unknown("virtio-gpu: 3D graphics could not start (failed); using the standard display"))
        XCTAssertNil(try dashboardLabel())
        var full = try status()
        XCTAssertEqual(full.graphicsMode, .basic3DOff)
        XCTAssertNil(full.d3d11ForwardingAdvertised)
        full.d3d11ForwardingAdvertised = true
        XCTAssertThrowsError(try NativeRuntimeCodec.validate(full, saved: .init(state: .missing, digest: nil)))
    }

    func testMissingFieldKeepsOldV1ResponseDecodable() throws {
        let value = NativeRuntimeSessionObservation(
            ownership: .owned, connectionState: "booting", acceptedConfigurationDigest: nil,
            configurationMatch: .unknown,
            ownedProcess: .init(token: UUID().uuidString, processID: 42), lastOwnedExit: nil,
            graphicsMode: nil)
        let bytes = try NativeRuntimeCodec.encode(value)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("graphicsMode"))
        XCTAssertEqual(try NativeRuntimeCodec.decode(NativeRuntimeSessionObservation.self, from: bytes, limit: 8192), value)
        try NativeRuntimeCodec.validate(value, saved: .init(state: .missing, digest: nil))
    }

    func testGraphicsClaimMustMatchOwnershipEvidence() throws {
        let process = NativeRuntimeProcessObservation(token: UUID().uuidString, processID: 42)
        let accepted: [(NativeRuntimeSessionObservation.Ownership, NativeRuntimeSessionObservation.GraphicsMode)] = [
            (.owned, .basic3DOff), (.owned, .experimental3D), (.attachedObservation, .unverified)]
        for (ownership, mode) in accepted {
            let value = NativeRuntimeSessionObservation(
                ownership: ownership, connectionState: "booting", acceptedConfigurationDigest: nil,
                configurationMatch: .unknown, ownedProcess: ownership == .owned ? process : nil,
                lastOwnedExit: nil, graphicsMode: mode)
            try NativeRuntimeCodec.validate(value, saved: .init(state: .missing, digest: nil))
        }
        let rejected = NativeRuntimeSessionObservation(
            ownership: .attachedObservation, connectionState: "booting", acceptedConfigurationDigest: nil,
            configurationMatch: .unknown, ownedProcess: nil, lastOwnedExit: nil, graphicsMode: .experimental3D)
        XCTAssertThrowsError(try NativeRuntimeCodec.validate(
            rejected, saved: .init(state: .missing, digest: nil)))
    }
}
