import AppKit
import SwiftUI

/// The library search text, as an AppKit text field whose own accessibility element carries
/// the identifier and reports an accessibility value set to the query.
///
/// SwiftUI's TextField exposes a separate accessibility node and updates its binding only from
/// edits made through its field editor, so an accessibility client that set the value changed
/// the text on screen but never the query.
struct LibrarySearchTextField: NSViewRepresentable {
    static let identifier = "bridgevm.library.search"
    @Binding var query: String
    /// Each increment makes the field the first responder (the hidden ⌘F button).
    let focusRequests: Int

    enum Action { case up, down, submit, endEditing }
    var navigate: ((Action) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> AccessibleTextField {
        let field = AccessibleTextField()
        field.placeholderString = "Search"
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.cell?.setAccessibilityIdentifier(Self.identifier) // the cell is the element; only it carries the identifier
        field.cell?.setAccessibilityLabel("Search virtual machines")
        field.toolTip = "Search virtual machines (⌘F)"
        field.stringValue = query
        field.delegate = context.coordinator
        (field.cell as? AccessibleTextFieldCell)?.report = { [weak coordinator = context.coordinator] in
            coordinator?.changed($0)
        }
        return field
    }

    func updateNSView(_ field: AccessibleTextField, context: Context) {
        let shouldFocus = context.coordinator.parent.focusRequests != focusRequests
        context.coordinator.parent = self
        if (field.currentEditor() as? NSTextView)?.hasMarkedText() != true && field.stringValue != query {
            field.stringValue = query
        }
        guard shouldFocus else { return }
        field.window?.makeFirstResponder(field)
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: LibrarySearchTextField
        init(_ parent: LibrarySearchTextField) { self.parent = parent }
        func changed(_ text: String) { if parent.query != text { parent.query = text } }
        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { changed(field.stringValue) }
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            parent.navigate?(.endEditing)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            let action: Action
            switch selector {
            case #selector(NSResponder.cancelOperation(_:)):
                guard !textView.string.isEmpty else { return false }
                control.stringValue = ""
                changed("")
                return true
            case #selector(NSResponder.moveUp(_:)): action = .up
            case #selector(NSResponder.moveDown(_:)): action = .down
            case #selector(NSResponder.insertNewline(_:)): action = .submit
            default: return false
            }
            guard let navigate = parent.navigate else { return false }
            changed(textView.string)
            navigate(action)
            return true
        }
    }
}

/// An AppKit text field is accessible through its cell; a set on the control goes there too.
final class AccessibleTextField: NSTextField {
    override class var cellClass: AnyClass? {
        get { AccessibleTextFieldCell.self }
        set {}
    }

    override func setAccessibilityValue(_ value: Any?) {
        guard let cell = cell as? AccessibleTextFieldCell else { return super.setAccessibilityValue(value) }
        cell.setAccessibilityValue(value)
    }
}

/// AppKit applies an accessibility value set without a text-change notification; this cell
/// applies it as the field's text and reports it, through either entry point a client uses.
final class AccessibleTextFieldCell: NSTextFieldCell {
    var report: ((String) -> Void)?

    override func setAccessibilityValue(_ value: Any?) {
        guard let text = value as? String else { return super.setAccessibilityValue(value) }
        if let field = controlView as? NSTextField { field.stringValue = text } else { stringValue = text }
        report?(text)
    }

    /// The deprecated entry point stays: NSTextFieldCell's own implementation sets the text without calling
    /// setAccessibilityValue(_:) (checked in process against the macOS 27 SDK), so the query would not follow.
    @available(macOS, deprecated: 10.10)
    override func accessibilitySetValue(_ value: Any?, forAttribute attribute: NSAccessibility.Attribute) {
        guard attribute == .value, let text = value as? String else {
            return super.accessibilitySetValue(value, forAttribute: attribute)
        }
        setAccessibilityValue(text)
    }
}
