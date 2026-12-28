import AppKit
import SwiftUI
import XCTest
@testable import BridgeVMControl

/// The library search field's AppKit accessibility element carries its identifier, and an
/// accessibility value set on it, which is what the accessibility server calls for a client's
/// AXUIElementSetAttributeValue, reaches the query the list filters by. An AppKit text
/// field is accessible through its cell, so the cell is the element checked here. The window
/// is deferred and never shown.
@MainActor
final class LibrarySearchFieldAccessibilityTests: XCTestCase {
    private final class Model: ObservableObject { @Published var query = "" }
    private struct Host: View {
        @ObservedObject var model: Model
        var body: some View {
            LibrarySearchField(query: $model.query, navigate: { action in
                if action != .endEditing { XCTFail("Unexpected search command: \(action)") }
            })
        }
    }

    func testAnAccessibilityValueSetOnTheFieldReachesTheQuery() async throws {
        let model = Model()
        let host = NSHostingView(rootView: Host(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 80),
                              styleMask: [], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        await settle(host)
        let fields = editable(host)
        XCTAssertEqual(fields.count, 1, "one editable text field")
        let field = try XCTUnwrap(fields.first)
        let element = try XCTUnwrap(field.cell)
        XCTAssertTrue(element.isAccessibilityElement())
        XCTAssertEqual(element.accessibilityRole(), .textField)
        XCTAssertEqual(element.accessibilityIdentifier(), "bridgevm.library.search", "the element carries the identifier")
        XCTAssertFalse(field.isAccessibilityElement() || field.accessibilityIdentifier() == "bridgevm.library.search",
                       "only the element carries it, so an accessibility walk finds the field once")
        // The list filters by name and VM ID only; the label names what is searched.
        XCTAssertEqual(field.placeholderString, "Search")
        XCTAssertEqual(element.accessibilityLabel(), "Search virtual machines")
        XCTAssertEqual(field.toolTip, "Search virtual machines (⌘F)")
        element.setAccessibilityValue("Indigo")
        await settle(host)
        XCTAssertEqual(element.accessibilityValue() as? String, "Indigo", "the element reads back the value")
        XCTAssertEqual(model.query, "Indigo", "the value set reaches the query")
        model.query = ""
        await settle(host)
        XCTAssertEqual(field.stringValue, "", "emptying the query, as the clear button does, empties the field")
        field.setAccessibilityValue("Amber")
        await settle(host)
        XCTAssertEqual(model.query, "Amber", "a set on the control reaches the query too")
        _ = element.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"),
                            with: "Teal", with: NSAccessibility.Attribute.value.rawValue)
        await settle(host)
        XCTAssertEqual(field.stringValue, "Teal")
        XCTAssertEqual(model.query, "Teal", "the legacy cell setter must update the query, not just the field")
        field.stringValue = "Typed"
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        await settle(host)
        XCTAssertEqual(model.query, "Typed", "typing still reaches the query")
    }

    func testEscapeClearsAnExistingFilterButLeavesMarkedTextToTheInputMethod() async throws {
        let model = Model()
        model.query = "서울"
        let host = NSHostingView(rootView: Host(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 80),
                              styleMask: [], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        await settle(host)
        let field = try XCTUnwrap(editable(host).first)
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        let cancel = #selector(NSResponder.cancelOperation(_:))
        editor.doCommand(by: cancel)
        await settle(host)
        XCTAssertEqual(model.query, "")
        XCTAssertEqual(editor.string, "")
        XCTAssertTrue(window.firstResponder === editor)

        editor.setMarkedText("서", selectedRange: NSRange(location: 1, length: 0),
                             replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        for command in [cancel, #selector(NSResponder.moveUp(_:)), #selector(NSResponder.moveDown(_:)),
                        #selector(NSResponder.insertNewline(_:))] {
            XCTAssertEqual(field.delegate?.control?(field, textView: editor, doCommandBy: command), false)
        }
        XCTAssertEqual(editor.string, "서")
    }

    private func editable(_ view: NSView) -> [NSTextField] {
        ((view as? NSTextField).map { $0.isEditable ? [$0] : [] } ?? []) + view.subviews.flatMap(editable)
    }

    private func settle(_ host: NSView) async {
        for _ in 0..<5 { await Task.yield() }
        host.layoutSubtreeIfNeeded()
    }
}
