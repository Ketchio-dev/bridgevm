import CoreGraphics
import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfSavedDisplayRestoreTests: XCTestCase {
    func testSavedResolutionReturnsAfterRestartWithoutOpeningADisplayWindow() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            session.config.guestResolution = "2560x1600"
            session.config.virtioGpu2d = true
            session.beginOwnedInputBoot()
            XCTAssertNil(session.displayResize.view)
            try append("BVAGENT READY host=test t=1\nBVAGENT SERVICE start t=2\n", fixture)
            session.poll()
            let resize = "RESIZE 2560x1600\n"
            XCTAssertEqual(try fixture.bytes(fixture.input), Data(resize.utf8))
            session.poll()
            XCTAssertEqual(try fixture.bytes(fixture.input), Data(resize.utf8), "one request per boot")

            try append(HvfGuestResetRecord.processRecreation + "\nBVINPUT open\nBVAGENT READY host=test t=3\n", fixture)
            session.poll()
            XCTAssertEqual(try fixture.bytes(fixture.input), Data(resize.utf8), "wait for the recreated helper's service")
            try append("BVAGENT SERVICE start t=4\n", fixture)
            session.poll()
            XCTAssertEqual(try fixture.bytes(fixture.input), Data((resize + resize).utf8))
            XCTAssertNil(session.displayResize.view, "restoration opens no display window")
        }
    }

    /// Until its first RESIZE, Windows keeps the firmware's display next to the virtio one, and Guest Tools refuses a
    /// click on a screenshot. `bridgevm app start` opens no window that would send one.
    func testAnAutomaticResolutionIsSentToAWindowlessVMWithTheDisplayDriver() throws {
        for (driver, sent) in [(true, "RESIZE 1280x800\n"), (false, "")] {
            let fixture = try HvfRuntimeKeyboardDraftFixture()
            defer { fixture.remove() }
            try fixture.withSession { session in
                session.config.virtioGpu2d = driver
                session.beginOwnedInputBoot()
                try append("BVAGENT READY host=test t=1\nBVAGENT SERVICE start t=2\n", fixture)
                session.poll()
                XCTAssertEqual(String(decoding: (try? fixture.bytes(fixture.input)) ?? Data(), as: UTF8.self), sent)
            }
        }
    }

    func testALaidOutRetinaWindowOverridesTheSavedBootResolution() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            session.config.guestResolution = "2560x1600"
            session.config.virtioGpu2d = true
            session.config.retinaResolution = true
            session.beginOwnedInputBoot()
            try append("BVAGENT READY host=test t=1\nBVAGENT SERVICE start t=2\n", fixture)
            session.poll()
            session.displayViewResized(to: CGSize(width: 1517, height: 931), scale: 2, settled: true)
            let before = "RESIZE 2560x1600\nRESIZE 3034x1862@200\n"
            XCTAssertEqual(try fixture.bytes(fixture.input), Data(before.utf8))
            try append(HvfGuestResetRecord.processRecreation + "\nBVINPUT open\nBVAGENT READY host=test t=3\nBVAGENT SERVICE start t=4\n", fixture)
            session.poll()
            XCTAssertEqual(try fixture.bytes(fixture.input), Data((before + "RESIZE 3034x1862@200\n").utf8))
        }
    }

    /// A library preference save reuses the stopped session. Only a surviving VM view gets to
    /// override the next startup mode. Drive the layout callback without opening a Mac window.
    func testDismantledDisplayCannotResizeTheNextWindowlessRun() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            session.config.virtioGpu2d = true
            session.config.retinaResolution = true
            try startAgain(session)
            let view = FBLayerView(session: session)
            session.displayViewResized(to: CGSize(width: 1517, height: 931), scale: 2, settled: true)
            XCTAssertEqual(try fixture.bytes(fixture.input), Data("RESIZE 3034x1862@200\n".utf8))
            session.markStopped()
            let crop = FBLayerView(session: session, crop: CGRect(x: 0, y: 0, width: 100, height: 80))
            defer { crop.teardown() }
            HvfFramebufferView.dismantleNSView(view, coordinator: ())
            session.config.guestResolution = "1920x1080"
            try startAgain(session)
            XCTAssertEqual(try fixture.bytes(fixture.input), Data(), "Never send stale pixels or DPI at boot")
            try fixture.appendLog("BVAGENT SERVICE start t=3\n")
            session.poll()
            XCTAssertEqual(try fixture.bytes(fixture.input), Data("RESIZE 1920x1080\n".utf8))
        }
    }

    func testLateDismantleKeepsTheReplacementViewSizeAcrossRuns() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            session.config.virtioGpu2d = true
            session.config.retinaResolution = true
            try startAgain(session)
            let old = FBLayerView(session: session)
            session.displayViewResized(to: CGSize(width: 900, height: 600), settled: true)
            session.displayViewResized(to: CGSize(width: 960, height: 620), settled: false)
            session.displayResize.viewClosed() // windowWillClose can precede SwiftUI dismantle
            XCTAssertNil(session.displayResize.latest)
            XCTAssertNil(session.displayResize.take(at: .infinity, fallback: .init(width: 1920, height: 1080)),
                         "Closing cancels the pending resize, not a request to restore the preset now")
            XCTAssertEqual(session.displayResize.sent?.command, "RESIZE 900x600@100")
            session.markStopped()
            let replacement = FBLayerView(session: session)
            defer { replacement.teardown() }
            session.displayViewResized(to: CGSize(width: 1280, height: 800), scale: 2, settled: true)
            HvfFramebufferView.dismantleNSView(old, coordinator: ())
            session.config.guestResolution = "1920x1080"
            try startAgain(session)
            let resize = "RESIZE 2560x1600@200\n"
            XCTAssertEqual(try fixture.bytes(fixture.input), Data(resize.utf8))
            try fixture.appendLog("BVAGENT SERVICE start t=3\n")
            session.poll()
            XCTAssertEqual(try fixture.bytes(fixture.input), Data((resize + resize).utf8))
        }
    }

    private func startAgain(_ session: HvfEngineSession) throws {
        try HvfRuntimePreparation.prepare(config: session.config)
        session.resetObservedRuntimeState(clearEvents: true)
        session.connectionState = .booting
        session.beginOwnedInputBoot()
        session.poll()
    }

    private func append(_ text: String, _ fixture: HvfRuntimeKeyboardDraftFixture) throws {
        let log = fixture.evidence.appendingPathComponent("run.log")
        if !FileManager.default.fileExists(atPath: log.path) { FileManager.default.createFile(atPath: log.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: log)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }
}
