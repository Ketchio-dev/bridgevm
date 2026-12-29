#if canImport(AppKit)
import SwiftUI

/// The display and Advanced Controls edit the same per-VM draft. Only Send submits it.
struct HvfSendTextPanel: View {
    @ObservedObject private var session: HvfEngineSession
    @ObservedObject private var draft: HvfKeyboardDraft
    @State private var editor = HvfDraftTextArea.Editor()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.hvfCloseSheet) private var closeSheet
    private let boot: Int

    init(session: HvfEngineSession) {
        self.session = session
        draft = session.keyboardDraft
        boot = session.guestBoot
    }

    private var canSend: Bool {
        session.guestBoot == boot && session.runsWindows && session.canSendMenuKeys
            && session.submittedKeyboardDraft == nil && !draft.text.isEmpty
    }

    private func close() { if let closeSheet { closeSheet() } else { dismiss() } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Send Text to Windows", systemImage: "keyboard").font(.headline)
            Text("Text goes to the active field in “\(session.displayTitle)”. Return adds a line.")
                .fixedSize(horizontal: false, vertical: true)
            HvfDraftTextArea(draft: draft, editor: editor)
                .frame(height: 154)
            HvfDraftFeedback(draft: draft, draftPending: session.submittedKeyboardDraft != nil, windows: true)
            HStack {
                Text("Check Windows before sending again.")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Close", action: close).keyboardShortcut(.cancelAction)
                Button("Send") {
                    guard canSend, editor.canSend(draft.text) else { return }
                    draft.submit(to: session)
                }
                .disabled(!canSend)
                .keyboardShortcut(.return, modifiers: .command)
                .buttonStyle(.borderedProminent)
                .accessibilityLabel("Send text to Windows")
                .accessibilityIdentifier("bridgevm.display.send-text.send")
            }
        }
        .padding(20)
        .frame(width: 500)
        .onChange(of: session.guestBoot) { _, _ in close() }
        .onChange(of: ObjectIdentifier(session.keyboardDraft)) { _, _ in close() }
    }
}

/// A plain text view keeps pasted line breaks and straight quotes. Never send marked IME text.
struct HvfDraftTextArea: NSViewRepresentable {
    let draft: HvfKeyboardDraft
    let editor: Editor

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.borderType = .bezelBorder
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.isRichText = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.font = .systemFont(ofSize: NSFont.systemFontSize)
        view.textContainerInset = NSSize(width: 4, height: 8)
        view.setAccessibilityLabel("Text to send to Windows")
        view.setAccessibilityIdentifier("bridgevm.display.send-text.input")
        editor.draft = draft
        editor.view = view
        view.delegate = editor
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = editor.view, !view.hasMarkedText(),
              !view.string.utf8.elementsEqual(draft.text.utf8) else { return }
        // A receipt or an edit in Advanced Controls replaced the whole text.
        // The undo ranges from the previous string no longer apply.
        editor.history.removeAllActions()
        view.string = draft.text
        view.setSelectedRange(NSRange(location: view.string.utf16.count, length: 0))
        view.scrollRangeToVisible(view.selectedRange())
    }

    @MainActor
    final class Editor: NSObject, NSTextViewDelegate {
        weak var draft: HvfKeyboardDraft?
        weak var view: NSTextView?
        let history = UndoManager()

        func undoManager(for view: NSTextView) -> UndoManager? { history }

        func textDidChange(_ notification: Notification) {
            guard let view, !view.hasMarkedText() else { return }
            draft?.text = view.string
        }

        func canSend(_ text: String) -> Bool {
            guard let view, !view.hasMarkedText() else { return false }
            return view.string.utf8.elementsEqual(text.utf8)
        }
    }
}
#endif
