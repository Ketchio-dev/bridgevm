import Combine
import Foundation

/// Owned by one runtime session, not by the currently selected library detail.
@MainActor
final class HvfKeyboardDraft: ObservableObject {
    @Published var text = "" {
        didSet { if submissionRefused { submissionRefused = false } }
    }
    @Published private(set) var submissionRefused = false
    @Published private(set) var unconfirmed: UUID?

    func submit(to session: HvfEngineSession) {
        guard session.keyboardDraft === self, !text.isEmpty, session.submittedKeyboardDraft == nil else { return }
        // A late receipt belongs to this attempt, even if the editor has been recreated.
        let submitted = text, previous = unconfirmed, attempt = UUID()
        unconfirmed = attempt
        var value = submitted
        let result = Self.submit(&value, to: session) { [weak self] in
            guard let self, unconfirmed == attempt else { return }
            if text.utf8.elementsEqual(submitted.utf8) { text = "" }
            unconfirmed = nil
        }
        submissionRefused = result == .refused
        if result == .legacyAttempted { text = value }
        if result != .acceptedForProcessing { unconfirmed = submissionRefused ? previous : nil }
    }

    @discardableResult
    static func submit(_ draft: inout String, to session: HvfEngineSession,
                       onSent: (@MainActor () -> Void)? = nil) -> HvfTextInputSubmission {
        guard session.submittedKeyboardDraft == nil else {
            let pending = session.legacyPaste.pending == nil ? "keyboard draft" : "clipboard paste"
            session.append(.unknown("text input refused: \(pending) pending"))
            return .refused
        }
        // A stopped VM has no reader, and starting it recreates input.ctl.
        // During boot, HID input still works before Guest Tools connects.
        guard session.connectionState != .stopped else { return .refused }
        let multiline = draft.utf8.contains { $0 == 10 || $0 == 13 }
        let delivery = HvfTextDraftDelivery(multiline: multiline, onSent: onSent)
        session.submittedKeyboardDraft = delivery
        let result = session.sendText(draft, draft: delivery)
        if result == .legacyAttempted { draft = "" }
        return result
    }
}
