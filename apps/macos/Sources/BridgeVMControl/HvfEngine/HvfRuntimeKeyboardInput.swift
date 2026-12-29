import SwiftUI
import Combine

struct HvfRuntimeKeyboardInput: View {
    @ObservedObject var session: HvfEngineSession
    @ObservedObject private var draft: HvfKeyboardDraft
    @State private var editor = HvfDraftEditor()

    init(session: HvfEngineSession) {
        self.session = session
        draft = session.keyboardDraft
    }

    private var draftPending: Bool { session.submittedKeyboardDraft != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HvfDraftField(text: $draft.text, editor: editor, prompt: "Text to send to Windows",
                              identifier: "bridgevm.runtime.keyboard.input", submit: submit)
                    .id(ObjectIdentifier(draft))
                Button("Send", action: submit)
                    .disabled(draft.text.isEmpty || draftPending)
                    .accessibilityLabel("Send text to Windows")
                    .accessibilityIdentifier("bridgevm.runtime.keyboard.send")
                    .help("When BridgeVM uses paste to send text, it replaces the contents of the Windows clipboard.")
            }
            HvfDraftFeedback(draft: draft, draftPending: draftPending, windows: !session.isLinuxGuest)
        }
    }

    private func submit() {
        guard editor.canSend(draft.text) else { return }
        draft.submit(to: session)
    }
}

struct HvfDraftFeedback: View {
    @ObservedObject var draft: HvfKeyboardDraft
    let draftPending: Bool
    let windows: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if windows && HvfTextInputPlan.needsPasteOnLegacyInput(draft.text) {
                Text("If BridgeVM pastes this text, it replaces what’s on the Windows clipboard even when Share clipboard is off.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if draftPending {
                Label("Waiting for Windows to confirm input…", systemImage: "clock")
                    .font(.callout).foregroundStyle(.secondary)
                    .accessibilityIdentifier("bridgevm.runtime.keyboard.pending")
            } else if let notice = draft.deliveryNotice {
                Label {
                    Text(notice)
                } icon: {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                }
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(draft.unconfirmed != nil ? "bridgevm.runtime.keyboard.unconfirmed"
                                             : "bridgevm.runtime.keyboard.refusal")
            }
        }
    }
}

/// Both the button and Return must see the same committed text as the field.
@MainActor
final class HvfDraftEditor {
    weak var field: NSTextField?

    func canSend(_ text: String) -> Bool {
        guard let field, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return false }
        return field.stringValue.utf8.elementsEqual(text.utf8)
    }
}

/// Return sends; moving focus only ends editing. Preserve line breaks for the receiver to handle.
struct HvfDraftField: NSViewRepresentable {
    @Binding var text: String
    let editor: HvfDraftEditor
    let prompt: String
    let identifier: String
    var monospaced = false
    let submit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = AccessibleTextField()
        editor.field = field
        field.bezelStyle = .roundedBezel
        // usesSingleLineMode would turn pasted line breaks into spaces.
        field.lineBreakMode = .byClipping
        field.maximumNumberOfLines = 1
        field.cell?.isScrollable = true
        if monospaced { field.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular) }
        field.placeholderString = prompt
        field.cell?.setAccessibilityLabel(prompt)
        field.cell?.setAccessibilityIdentifier(identifier)
        (field.cell as? AccessibleTextFieldCell)?.report = { [weak coordinator = context.coordinator] in
            coordinator?.parent.text = $0
        }
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.send)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if (field.currentEditor() as? NSTextView)?.hasMarkedText() != true,
           !field.stringValue.utf8.elementsEqual(text.utf8) {
            field.stringValue = text
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: HvfDraftField
        init(_ parent: HvfDraftField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        @objc func send() { parent.submit() }

        // Undo and Redo can change the field editor without a controlTextDidChange callback.
        // Observe only this editing session’s own undo manager.
        private var history: AnyCancellable?

        func controlTextDidBeginEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTextField,
                  let editor = field.currentEditor() as? NSTextView, let manager = editor.undoManager else { return }
            let center = NotificationCenter.default
            history = center.publisher(for: .NSUndoManagerDidUndoChange, object: manager)
                .merge(with: center.publisher(for: .NSUndoManagerDidRedoChange, object: manager))
                .sink { [weak self, weak field, weak editor] _ in
                    guard let editor, field?.currentEditor() === editor, !editor.hasMarkedText() else { return }
                    self?.parent.text = editor.string
                }
        }

        func controlTextDidEndEditing(_ notification: Notification) { history = nil }
    }
}
