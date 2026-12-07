import AppKit
import SwiftUI
import XCTest
@testable import BridgeVMControl

@MainActor
final class LibrarySearchFieldEdgeTests: XCTestCase {
    /// In Dark Mode the search field's fill (text background) is the page's colour (window background), so a
    /// field without an edge could not be seen. A row across the field's left edge must change colour.
    func testTheSearchFieldHasAVisibleEdgeInDarkMode() async throws {
        let view = LibrarySearchField(query: .constant(""))
            .frame(width: 300).padding(20).background(LibraryAppearance.canvas)
        let host = NSHostingView(rootView: view)
        host.appearance = NSAppearance(named: .darkAqua)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 340, height: 100), styleMask: [.titled],
                              backing: .buffered, defer: true)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        defer { window.contentView = nil }
        await FirstRunOptionalRecoveryFixture.settle(host)
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        // The middle row, from the page (x 0–19) into the field (x 20…): skip the magnifying glass at x ≥ 30.
        let y = rep.pixelsHigh / 2
        let scale = rep.pixelsWide / Int(host.bounds.width)
        let row = (0..<(28 * scale)).compactMap { rep.colorAt(x: $0, y: y)?.usingColorSpace(.sRGB) }
            .map { Int(($0.redComponent * 255).rounded()) }
        let page = row[0]
        XCTAssertTrue(row.contains { abs($0 - page) >= 6 }, "page \(page), row \(row)")
    }
}
