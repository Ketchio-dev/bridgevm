#if canImport(AppKit)
import AppKit
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfDisplaySurfaceAccessibilityTests: XCTestCase {
    func testValueReportsOnlyAPresentedFrame() {
        let waiting = "Waiting for Windows to show a picture"
        XCTAssertEqual(HvfDisplaySurfaceAccessibility.value(.zero), waiting)
        XCTAssertEqual(HvfDisplaySurfaceAccessibility.value(CGSize(width: 1920, height: 0)), waiting)
        XCTAssertEqual(HvfDisplaySurfaceAccessibility.value(CGSize(width: 1920, height: 1080)), "1920 by 1080 pixels")
    }

    func testFramebufferViewStartsWithoutAFrame() {
        let view = makeView()
        defer { view.teardown() }
        XCTAssertTrue(view.isAccessibilityElement())
        XCTAssertEqual(view.accessibilityRole(), .image)
        XCTAssertEqual(view.accessibilityLabel(), "Windows display")
        XCTAssertEqual(view.accessibilityIdentifier(), "bridgevm.runtime.display.surface")
        XCTAssertEqual(view.accessibilityValue() as? String, "Waiting for Windows to show a picture")
    }

    func testALinuxDisplayNamesLinux() {
        let view = makeView(linux: true)
        defer { view.teardown() }
        XCTAssertEqual(view.accessibilityLabel(), "Linux display")
        XCTAssertEqual(view.accessibilityHelp(), "Keys and clicks go to Linux. Use the Virtual Machine menu to pause, restart or shut down.")
        XCTAssertEqual(view.accessibilityValue() as? String, "Waiting for Linux to show a picture")
    }

    /// App Windows: an app window's view shows part of the guest image, so VoiceOver gets the size of that part, the
    /// window's visible frame (else its crop), not the whole Windows desktop's; the VM window's view keeps the latter.
    func testAnAppWindowReportsTheSizeItShows() {
        let desktop = CGSize(width: 1920, height: 984)
        let vm = makeView()
        let app = makeView(crop: CGRect(x: 265, y: 212, width: 906, height: 551))
        defer { vm.teardown(); app.teardown() }
        app.visibleFrame = CGRect(x: 273, y: 220, width: 890, height: 535)
        XCTAssertEqual(app.accessibilityValue() as? String, "Waiting for Windows to show a picture")
        vm.show(NSImage(), guestSize: desktop)
        app.show(NSImage(), guestSize: desktop)
        XCTAssertEqual(vm.accessibilityValue() as? String, "1920 by 984 pixels")
        XCTAssertEqual(app.accessibilityValue() as? String, "890 by 535 pixels")
        app.visibleFrame = CGRect(x: 0, y: 0, width: 1920, height: 938) // maximized
        XCTAssertEqual(app.accessibilityValue() as? String, "1920 by 938 pixels")
        app.visibleFrame = nil
        XCTAssertEqual(app.accessibilityValue() as? String, "906 by 551 pixels")
        app.crop = CGRect(x: 0, y: 0, width: 300, height: 200)
        XCTAssertEqual(app.accessibilityValue() as? String, "300 by 200 pixels")
    }

    /// VoiceOver reads the help aloud: outside the end-to-end harness it says where input goes, and a press
    /// never turns it into the harness's press count.
    func testAPressOutsideTheEndToEndHarnessKeepsThePlainHelp() throws {
        let view = makeView()
        defer { view.teardown() }
        let help = "Keys and clicks go to Windows. Use the Virtual Machine menu to pause, restart or shut down."
        XCTAssertEqual(view.accessibilityHelp(), help)
        view.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: CGPoint(x: 10, y: 10), modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        XCTAssertEqual(view.accessibilityHelp(), help)
    }

    /// The harness reads a missing help as no press yet (T17DisplayInputDiagnostic), so it gets no sentence.
    func testTheEndToEndHarnessReadsWhereThePressWent() {
        let view = NSView()
        HvfDisplaySurfaceAccessibility.configure(view, reports: true)
        XCTAssertNil(view.accessibilityHelp())
        HvfDisplaySurfaceAccessibility.notePress(view, count: 2, outcome: "no-guest-size", reports: true)
        XCTAssertEqual(view.accessibilityHelp(), "presses=2 last=no-guest-size")
    }

    private func makeView(crop: CGRect? = nil, linux: Bool = false) -> FBLayerView {
        let root = URL(fileURLWithPath: "/tmp/bridgevm-surface-" + UUID().uuidString)
        var config = HvfEngineConfig(
            targetDiskPath: "target", uefiVarsPath: "vars", evidenceDir: root.path,
            watchdogMs: nil, ramMiB: 6144, smpCpus: 4, clipboardSync: true,
            shareHostDir: nil, shareGuestDir: nil, virtioNet: true, virtioGpu3d: false,
            nvmeBufferedIO: true, ctlFilePath: root.appendingPathComponent("agent.ctl").path)
        config.linuxGuest = linux
        return FBLayerView(session: HvfEngineSession(config: config, repoRoot: root) { _ in true }, crop: crop)
    }
}
#endif
