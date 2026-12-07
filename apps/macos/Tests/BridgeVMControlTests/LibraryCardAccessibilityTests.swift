import AppKit
import SwiftUI
import XCTest
@testable import BridgeVMControl

@MainActor
final class LibraryCardAccessibilityTests: XCTestCase {
    /// With GroupBox, the "Files to import" title listed each of the box's elements two or three times in
    /// AXServesAsTitleForUIElements, and an accessibility client crashed reading this page.
    func testImportPageTitlesListEachElementOnce() async throws {
        let fixture = try FirstRunImportTransactionFixture()
        defer { fixture.remove() }
        let library = LibraryModel(rootURL: fixture.library, migrateLegacy: false, startsModelsAutomatically: false)
        library.selectedID = LibraryModel.firstRunImportSelectionID
        let host = NSHostingView(rootView: FirstRunView(library: library))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 900),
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

        func get(_ object: NSObject, _ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
        }
        var pending: [NSObject] = [host]
        var seen = Set<ObjectIdentifier>()
        var titles = 0
        while let object = pending.popLast(), seen.count < 5_000 {
            guard seen.insert(ObjectIdentifier(object)).inserted else { continue }
            let titled = (get(object, "accessibilityServesAsTitleForUIElements") as? [Any] ?? []).compactMap { $0 as? NSObject }
            if !titled.isEmpty {
                titles += 1
                let label = get(object, "accessibilityValue") ?? get(object, "accessibilityLabel") ?? "?"
                XCTAssertEqual(Set(titled.map(ObjectIdentifier.init)).count, titled.count,
                               "\(label) lists an element more than once as the one it titles")
            }
            pending.append(contentsOf: (get(object, "accessibilityChildren") as? [Any] ?? []).compactMap { $0 as? NSObject })
        }
        XCTAssertGreaterThan(seen.count, 20, "the page's accessibility tree was built")
        XCTAssertGreaterThan(titles, 0, "the steppers keep their one-to-one titles")
    }
}
