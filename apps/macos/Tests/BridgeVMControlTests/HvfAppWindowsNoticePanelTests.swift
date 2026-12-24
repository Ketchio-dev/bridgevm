import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import XCTest
@testable import BridgeVMControl

/// App Windows hides the VM window and the notices over it: while one shows, it shows in a small panel of its own.
@MainActor
final class HvfAppWindowsNoticePanelTests: XCTestCase {
    private final class NoWindow: HvfAppMacWindow {
        func update(_ window: HvfAppWindow, frame: CGRect, crop: CGRect) {}
        func order(behind other: any HvfAppMacWindow) {}
        func orderFront() {}
        func windowsAnswered() {}
        func activate() -> Bool { false }
        func close() {}
    }

    private final class NoWindows: HvfAppWindowFactory {
        func makeWindow(for window: HvfAppWindow, frame: CGRect, crop: CGRect, owner: (any HvfAppMacWindow)?,
                        act: @escaping @MainActor (HvfAppWindowAction) -> Void) -> any HvfAppMacWindow { NoWindow() }
    }

    /// Real panel: Guest Tools stopped answering or the disk is nearly full while the app windows froze, and nothing
    /// said so. The strip shows bottom centre of the screen above the Dock, the strips' size, never key, until it goes
    /// or App Windows ends.
    func testALowSpaceNoticeShowsInAPanelWhileAppWindowsIsOn() throws {
        _ = NSApplication.shared
        let wasActive = HvfAppWindowsNoticePanel.appIsActive, post = HvfNoticeAnnouncement.post
        var spoken: [String] = []
        HvfAppWindowsNoticePanel.appIsActive = { true }
        HvfNoticeAnnouncement.post = { spoken.append($0) }
        defer { HvfAppWindowsNoticePanel.appIsActive = wasActive; HvfNoticeAnnouncement.post = post }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = HvfEngineConfig(
            targetDiskPath: "target", uefiVarsPath: "vars", evidenceDir: root.path,
            watchdogMs: nil, ramMiB: 6144, smpCpus: 4, clipboardSync: true,
            shareHostDir: nil, shareGuestDir: nil, virtioNet: true, virtioGpu3d: false,
            nvmeBufferedIO: true, ctlFilePath: root.appendingPathComponent("agent.ctl").path)
        try "BVAGENT READY host=test t=1\nBVAGENT SERVICE start t=2\n".write(
            to: root.appendingPathComponent("run.log"), atomically: true, encoding: .utf8)
        let session = HvfEngineSession(config: config, repoRoot: root) { _ in true }
        // Attach polls immediately. Use the same clock for that first check and the simulated low space.
        session.ownedStartNow = { 0 }
        session.freeSpace = { _ in HvfLowSpaceNotice.threshold }
        XCTAssertTrue(session.attachToRunningVM())
        session.timer?.invalidate()
        session.timer = nil // no poll reads this Mac's free space over the notice set below
        session.displayViewResized(to: CGSize(width: 1280, height: 800), scale: 2, settled: true)
        // A 1440x900 screen with a 25 pt menu bar and a 60 pt Dock.
        let screen = CGRect(x: 0, y: 60, width: 1440, height: 815)
        let controller = HvfAppWindowsController(session: session, factory: NoWindows(),
            desktop: HvfAppWindowsDesktop(visibleFrame: screen, backingScale: 2, retina: nil)) { _, hid in hid() }
        defer { controller.leave() }
        func settle(_ done: () -> Bool) {
            let deadline = Date().addingTimeInterval(2)
            while !done(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }
        func showLowSpace() {
            session.lowSpaceNotice.refresh(now: HvfLowSpaceNotice.interval, running: true, disk: { root },
                                           available: { _ in 1_000_000_000 })
        }

        XCTAssertTrue(controller.enter())
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let panel = try XCTUnwrap(controller.notices?.panel, "App Windows has a notice panel")
        XCTAssertFalse(panel.isVisible, "nothing to show: no panel")

        showLowSpace()
        let text = try XCTUnwrap(session.lowSpaceNotice.text)
        settle { panel.isVisible }
        XCTAssertTrue(panel.isVisible, "the low-space notice shows in the panel")
        XCTAssertFalse(panel.isKeyWindow, "the app window keeps the keyboard")
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertEqual(panel.level, .floating)
        XCTAssertTrue(panel.hidesOnDeactivate, "it floats over BridgeVM's windows only")
        XCTAssertTrue(screen.contains(panel.frame), "inside the visible frame: \(panel.frame)")
        XCTAssertEqual(panel.frame.midX, screen.midX, accuracy: 0.5, "centred")
        XCTAssertEqual(panel.frame.minY, screen.minY, accuracy: 0.5, "right above the Dock")
        XCTAssertGreaterThan(panel.frame.height, 0)
        XCTAssertLessThan(panel.frame.height, 200, "the strip's size, not the screen's")
        XCTAssertLessThan(panel.frame.width, screen.width / 2)
        XCTAssertEqual(spoken, [text], "VoiceOver hears it from the panel")

        // The Mac screen changes (the Dock moves, another resolution): the panel stays bottom centre of the new one.
        let moved = CGRect(x: 0, y: 0, width: 1920, height: 1055)
        controller.useDesktop(HvfAppWindowsDesktop(visibleFrame: moved, backingScale: 1, retina: nil))
        XCTAssertEqual(panel.frame.midX, moved.midX, accuracy: 0.5, "centred on the new screen: \(panel.frame)")
        XCTAssertEqual(panel.frame.minY, moved.minY, accuracy: 0.5)
        XCTAssertTrue(panel.isVisible)

        // Its close button, clicked: the panel is never key, so the click must work in a window that is not.
        func enhanced(_ on: Bool) { // SwiftUI builds its accessibility tree, which finds the button, for a client only
            _ = NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"),
                                             with: on as NSNumber, with: "AXEnhancedUserInterface")
        }
        enhanced(true)
        defer { enhanced(false) }
        var found: NSRect?
        settle { found = Self.element(in: panel.contentView, id: { $0.hasSuffix(".close") }); return found != nil }
        let close = try XCTUnwrap(found, "the strip's close button")
        let spot = panel.convertPoint(fromScreen: NSPoint(x: close.midX, y: close.midY))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            panel.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: spot, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1)))
        }
        settle { !panel.isVisible }
        XCTAssertNil(session.lowSpaceNotice.text, "the click closed the notice")
        XCTAssertFalse(panel.isVisible, "gone with the notice")

        session.lowSpaceNotice.reset()
        showLowSpace()
        settle { panel.isVisible }
        XCTAssertTrue(panel.isVisible)
        controller.leave()
        XCTAssertFalse(panel.isVisible, "gone when App Windows ends, the VM window shows the notice again")
        XCTAssertNil(controller.notices)
    }

    /// The SwiftUI accessibility node whose identifier `id` accepts, and its frame on screen.
    private static func element(in root: Any?, id: (String) -> Bool) -> NSRect? {
        func get(_ object: NSObject, _ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
        }
        var pending = [root as? NSObject].compactMap { $0 }
        var seen = Set<ObjectIdentifier>()
        while let object = pending.popLast(), seen.count < 5_000 {
            guard seen.insert(ObjectIdentifier(object)).inserted else { continue }
            if let identifier = get(object, "accessibilityIdentifier") as? String, id(identifier),
               let frame = (object as AnyObject).accessibilityFrame?() {
                return frame
            }
            pending.append(contentsOf: (get(object, "accessibilityChildren") as? [Any] ?? []).compactMap { $0 as? NSObject })
        }
        return nil
    }
}
