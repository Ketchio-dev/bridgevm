import AppKit
import SwiftUI
import XCTest
@testable import BridgeVMControl

@MainActor
final class LibraryDashboardNavigationTests: XCTestCase {
    func testSearchFieldReturnOpensTheOnlyMatchingVM() async throws {
        let f = try LibraryDashboardNavigationFixture()
        defer { f.clean() }
        var duplicate = try XCTUnwrap(f.library.vms.first)
        duplicate.name = "서울"
        duplicate.id = "seoul-a"
        f.library.vms.append(duplicate)
        duplicate.id = "seoul-b"
        f.library.vms.append(duplicate)
        f.library.selectedID = nil
        let host = NSHostingView(rootView: CommandPaletteView(library: f.library) { XCTFail("Unexpected Create action") })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 400),
            styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        await Task.yield()
        host.layoutSubtreeIfNeeded()

        func editableField(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable { return field }
            return view.subviews.lazy.compactMap { editableField(in: $0) }.first
        }
        let field = try XCTUnwrap(editableField(in: host))
        XCTAssertTrue(window.makeFirstResponder(field))
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))

        // A blank search lists several actions, including Create.
        window.sendEvent(enter)
        XCTAssertNil(f.library.selectedID)
        XCTAssertTrue(window.makeFirstResponder(field))
        let searchEditor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        searchEditor.insertText("Owned", replacementRange: NSRange(location: 0, length: 0))
        await Task.yield()
        host.layoutSubtreeIfNeeded()
        searchEditor.setMarkedText("Owned", selectedRange: NSRange(location: 5, length: 0),
                                   replacementRange: NSRange(location: 0, length: 5))
        XCTAssertTrue(searchEditor.hasMarkedText())
        window.sendEvent(enter)
        XCTAssertNil(f.library.selectedID, "Return while composing belongs to the input method")

        searchEditor.insertText("서울", replacementRange: NSRange(location: 0, length: 5))
        await Task.yield()
        window.sendEvent(enter)
        XCTAssertNil(f.library.selectedID)
        let down = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\u{f701}",
            charactersIgnoringModifiers: "\u{f701}", isARepeat: false, keyCode: 125))
        window.sendEvent(down)
        window.sendEvent(down)
        window.sendEvent(enter)
        XCTAssertEqual(f.library.selectedID, "seoul-b")

        f.library.selectedID = nil
        searchEditor.insertText("Owned", replacementRange: NSRange(location: 0, length: 2))
        await Task.yield()
        window.sendEvent(enter)
        XCTAssertEqual(f.library.selectedID, "owned")
    }

    /// The library search finds “Café” from “cafe” (localizedStandardContains); ⌘K matched case but not accents, so
    /// Go to Café was out of reach unless the user typed the accent.
    func testPaletteFindsAVMNameTypedWithoutItsAccents() async throws {
        let f = try LibraryDashboardNavigationFixture()
        defer { f.clean() }
        f.library.vms[0].name = "Café"
        f.library.selectedID = nil
        let host = NSHostingView(rootView: CommandPaletteView(library: f.library) { XCTFail("Unexpected Create action") })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 400),
            styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        await Task.yield()
        host.layoutSubtreeIfNeeded()
        func editableField(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable { return field }
            return view.subviews.lazy.compactMap { editableField(in: $0) }.first
        }
        let field = try XCTUnwrap(editableField(in: host))
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText("cafe", replacementRange: NSRange(location: 0, length: 0))
        await Task.yield()
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        window.sendEvent(enter)
        XCTAssertEqual(f.library.selectedID, "owned")
    }

    func testRefreshLibraryReadsExternalChangesAndKeepsTheSelectedVM() throws {
        let f = try LibraryDashboardNavigationFixture()
        defer { f.clean() }
        var record = try XCTUnwrap(f.library.vms.first)
        record.name = "外部 변경"
        XCTAssertTrue(VMLibrary.save(record, rootURL: f.root))
        XCTAssertNotEqual(f.library.selectedDetail?.config.name, record.name)

        try f.paletteCommand("Refresh Library").action()

        XCTAssertEqual(f.library.selectedID, record.slug)
        XCTAssertEqual(f.library.selectedDetail?.config.name, record.name)
        XCTAssertFalse(try XCTUnwrap(f.library.selectedModel).running)
    }
}
