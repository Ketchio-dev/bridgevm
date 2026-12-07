import AppKit
import SwiftUI
import XCTest
@testable import BridgeVMControl

@MainActor
final class LibraryDashboardRuntimeIdentifierTests: XCTestCase {
    /// Restart and Pause had identifiers; Shut Down, the one beside them, had none.
    func testEveryRuntimeButtonHasAnIdentifier() async throws {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        let saved = f.config()
        f.save(saved)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        session.connectionState = .booting
        let controls = LibraryDashboardRuntimeControls(config: saved, model: library.model(for: saved),
            library: library, session: session, showAdvanced: {}, showSettings: {})
        let host = NSHostingView(rootView: controls.frame(width: 900))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 300),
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

        let buttons = Self.buttons(in: host)
        for title in ["Shut Down", "Restart", "Pause"] {
            let button = try XCTUnwrap(buttons.first { $0.label == title }, "no \(title) button in \(buttons)")
            XCTAssertEqual(button.identifier, "bridgevm.dashboard.runtime.\(title == "Shut Down" ? "stop" : title.lowercased())")
        }
    }

    private static func buttons(in root: NSView) -> [(label: String?, identifier: String?)] {
        func get(_ object: NSObject, _ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
        }
        var found: [(label: String?, identifier: String?)] = []
        var pending: [NSObject] = [root]
        var seen = Set<ObjectIdentifier>()
        while let object = pending.popLast(), seen.count < 5_000 {
            guard seen.insert(ObjectIdentifier(object)).inserted else { continue }
            if get(object, "accessibilityRole") as? String == "AXButton" {
                found.append((get(object, "accessibilityLabel") as? String, get(object, "accessibilityIdentifier") as? String))
            }
            pending.append(contentsOf: (get(object, "accessibilityChildren") as? [Any] ?? []).compactMap { $0 as? NSObject })
        }
        return found
    }
}
