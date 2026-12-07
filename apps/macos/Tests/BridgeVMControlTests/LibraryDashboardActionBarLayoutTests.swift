import AppKit
import SwiftUI
import XCTest
@testable import BridgeVMControl

@MainActor
final class LibraryDashboardActionBarLayoutTests: XCTestCase {
    /// While Windows runs, the action bar holds Open Display, three runtime icons, Settings, Advanced
    /// Controls and More. In a narrow dashboard the one row cut Open Display down to "Open…" or "O".
    func testANarrowDashboardKeepsOpenDisplayWhole() async throws {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        let saved = f.config()
        f.save(saved)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        session.connectionState = .booting
        let controls = LibraryDashboardRuntimeControls(config: saved, model: library.model(for: saved),
            library: library, session: session, showAdvanced: {}, showSettings: {})

        func primaryWidth(at width: CGFloat) async throws -> CGFloat {
            let host = NSHostingView(rootView: controls.frame(width: width).fixedSize(horizontal: false, vertical: true))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 300),
                                  styleMask: [.titled], backing: .buffered, defer: true)
            window.contentView = host
            defer { window.contentView = nil }
            await FirstRunOptionalRecoveryFixture.settle(host)
            let frame = try XCTUnwrap(Self.frame(of: "bridgevm.dashboard.primary", in: host), "no primary button at \(width)")
            return frame.width
        }
        _ = NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"),
                                         with: true as NSNumber, with: "AXEnhancedUserInterface")
        defer {
            _ = NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"),
                                             with: false as NSNumber, with: "AXEnhancedUserInterface")
        }
        let whole = try await primaryWidth(at: 900)
        for width: CGFloat in [420, 340] {
            let narrow = try await primaryWidth(at: width)
            XCTAssertEqual(narrow, whole, accuracy: 1, "Open Display is \(narrow) pt wide at \(width) pt, \(whole) pt when it fits")
        }
    }

    private static func frame(of identifier: String, in root: NSView) -> NSRect? {
        func get(_ object: NSObject, _ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
        }
        var pending: [NSObject] = [root]
        var seen = Set<ObjectIdentifier>()
        while let object = pending.popLast(), seen.count < 5_000 {
            guard seen.insert(ObjectIdentifier(object)).inserted else { continue }
            if get(object, "accessibilityIdentifier") as? String == identifier {
                return (object.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue
            }
            pending.append(contentsOf: (get(object, "accessibilityChildren") as? [Any] ?? []).compactMap { $0 as? NSObject })
        }
        return nil
    }
}
