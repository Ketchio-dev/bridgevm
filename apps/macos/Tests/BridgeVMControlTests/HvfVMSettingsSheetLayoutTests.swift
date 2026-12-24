import AppKit
import SwiftUI
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfVMSettingsSheetLayoutTests: XCTestCase {
    /// In the grouped settings form a titled TextField also draws its title as a row label. The share
    /// rows showed "Mac folder" twice, and the Windows example path as a label beside a right-aligned
    /// field that held the same path.
    func testSharingRowsShowEachLabelOnceAndThePathOnlyInItsField() async throws {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        var saved = f.config()
        saved.sharedFolderHostPath = f.root.appendingPathComponent("Share").path
        saved.sharedFolderGuestPath = "C:\\bridgevm-share"
        saved.clipboardSyncEnabled = false // The disclosure must be readable before turning sharing back on.
        f.save(saved)
        let session = try XCTUnwrap(f.library().hvfRuntimeDetailSession(for: saved))
        var sheet = HvfVMSettingsSheet(session: session)
        sheet.captureHeight = 2400
        let host = NSHostingView(rootView: sheet)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 2400),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        // SwiftUI builds its accessibility elements only once an assistive client asks for them, as
        // VoiceOver does by setting this app attribute (through the informal AX setter, like the reads).
        func enhanced(_ on: Bool) {
            _ = NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"),
                                             with: on as NSNumber, with: "AXEnhancedUserInterface")
        }
        enhanced(true)
        defer { enhanced(false) }
        await FirstRunOptionalRecoveryFixture.settle(host)

        let sharing = try XCTUnwrap(Self.group(containing: "bridgevm.runtime.share.enabled", in: host),
                                    "Sharing section is not in the sheet's accessibility tree")
        let texts = sharing.compactMap { $0.role == "AXStaticText" ? $0.value : nil }
        XCTAssertEqual(texts.filter { $0.contains("both ways") && $0.contains("Windows can delete or replace") }.count,
                       1, "Shown texts: \(texts)")
        XCTAssertEqual(texts.filter { $0.contains("back on") && $0.contains("Mac’s current clipboard to Windows") }.count,
                       1, "Shown texts: \(texts)")
        XCTAssertEqual(texts.filter { $0 == "Mac folder" }.count, 1, "Shown texts: \(texts)")
        XCTAssertEqual(texts.filter { $0 == "Windows folder" }.count, 1, "Shown texts: \(texts)")
        XCTAssertFalse(texts.contains("C:\\bridgevm-share"), "The example path is shown as a label: \(texts)")
        let hostField = try XCTUnwrap(sharing.first { $0.identifier == "bridgevm.runtime.share.host" })
        XCTAssertEqual(hostField.role, "AXTextField")
        XCTAssertEqual(hostField.label, "Mac folder")
        XCTAssertEqual(hostField.value, saved.sharedFolderHostPath)
        let guestField = try XCTUnwrap(sharing.first { $0.identifier == "bridgevm.runtime.share.guest" })
        XCTAssertEqual(guestField.role, "AXTextField")
        XCTAssertEqual(guestField.label, "Windows folder")
        XCTAssertEqual(guestField.value, "C:\\bridgevm-share")
        for path in [saved.sharedFolderHostPath, saved.sharedFolderGuestPath].compactMap({ $0 }) {
            let field = try XCTUnwrap(FirstRunOptionalRecoveryFixture.fields(host).first { $0.stringValue == path })
            XCTAssertNotEqual(field.alignment, .right, "\(path) is right-aligned like a value, not an input")
            if path == saved.sharedFolderGuestPath { XCTAssertEqual(field.placeholderString, "C:\\bridgevm-share") }
        }
    }

    /// Every menu in the form ends at the row's trailing edge. Resolution and Command key were
    /// fixed-size pickers, so their menus sat in the middle of the row.
    func testMenusLineUpAtTheTrailingEdge() async throws {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        var saved = f.config()
        saved.virtioDisplayDriverInstalled = true
        f.save(saved)
        let session = try XCTUnwrap(f.library().hvfRuntimeDetailSession(for: saved))
        var sheet = HvfVMSettingsSheet(session: session)
        sheet.captureHeight = 2400
        let host = NSHostingView(rootView: sheet)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 2400),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        func enhanced(_ on: Bool) {
            _ = NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"),
                                             with: on as NSNumber, with: "AXEnhancedUserInterface")
        }
        enhanced(true)
        defer { enhanced(false) }
        await FirstRunOptionalRecoveryFixture.settle(host)

        // Both nil and false show the switch as off. The nearby text distinguishes
        // unmanaged scaling from an explicit request for 100% on every window resize.
        for (value, phrase) in [(nil, "keeps its own scaling"), (true, "native pixels"), (false, "requests 100% scaling")] as [(Bool?, String)] {
            session.config.retinaResolution = value
            await FirstRunOptionalRecoveryFixture.settle(host)
            let display = try XCTUnwrap(Self.group(containing: "bridgevm.runtime.retina-resolution", in: host))
            let text = display.compactMap { $0.role == "AXStaticText" ? $0.value : nil }
            XCTAssertTrue(text.contains { $0.contains(phrase) }, "Expected \(phrase) in \(text)")
        }
        let menus = Self.elements(in: host).filter { $0.role == "AXPopUpButton" }
            .map { ($0.label ?? "?", $0.frame.maxX) }
        XCTAssertGreaterThanOrEqual(menus.count, 3, "\(menus)")
        let edges = menus.map(\.1)
        XCTAssertLessThan((edges.max() ?? 0) - (edges.min() ?? 0), 4, "Menu trailing edges: \(menus)")
    }

    /// Every accessibility element under `root`, with its role, label and frame.
    private static func elements(in root: NSView) -> [(role: String?, label: String?, frame: NSRect)] {
        var found: [(role: String?, label: String?, frame: NSRect)] = []
        var pending: [NSObject] = [root]
        var seen = Set<ObjectIdentifier>()
        while let object = pending.popLast(), seen.count < 5_000 {
            guard seen.insert(ObjectIdentifier(object)).inserted else { continue }
            let role = object.responds(to: NSSelectorFromString("accessibilityRole"))
                ? object.perform(NSSelectorFromString("accessibilityRole"))?.takeUnretainedValue() as? String : nil
            let label = object.responds(to: NSSelectorFromString("accessibilityLabel"))
                ? object.perform(NSSelectorFromString("accessibilityLabel"))?.takeUnretainedValue() as? String : nil
            let frame = (object.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue ?? .zero
            found.append((role, label, frame))
            let children = object.responds(to: NSSelectorFromString("accessibilityChildren"))
                ? (object.perform(NSSelectorFromString("accessibilityChildren"))?.takeUnretainedValue() as? [Any] ?? []) : []
            pending.append(contentsOf: children.compactMap { $0 as? NSObject })
        }
        return found
    }

    private struct Node {
        let role, identifier, label, value: String?
    }

    /// The direct children of the sheet's accessibility group that holds `identifier`. SwiftUI's
    /// elements answer the AX selectors without declaring NSAccessibilityProtocol.
    private static func group(containing identifier: String, in root: NSView) -> [Node]? {
        func get(_ object: NSObject, _ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
        }
        func node(_ object: NSObject) -> Node {
            Node(role: get(object, "accessibilityRole") as? String,
                 identifier: get(object, "accessibilityIdentifier") as? String,
                 label: get(object, "accessibilityLabel") as? String,
                 value: get(object, "accessibilityValue") as? String)
        }
        var pending: [NSObject] = [root]
        var seen = Set<ObjectIdentifier>()
        while let object = pending.popLast(), seen.count < 5_000 {
            guard seen.insert(ObjectIdentifier(object)).inserted else { continue }
            let children = (get(object, "accessibilityChildren") as? [Any] ?? []).compactMap { $0 as? NSObject }
            let nodes = children.map(node)
            if nodes.contains(where: { $0.identifier == identifier }) { return nodes }
            pending.append(contentsOf: children)
        }
        return nil
    }
}
