import Combine
import Foundation

/// Owned by one runtime session, not by the currently selected library detail.
@MainActor
final class HvfKeyboardDraft: ObservableObject {
    @Published var text = "" {
        didSet {
            // Editing starts a new draft, even if the user later retypes the submitted text.
            guard submissionRefused || unconfirmed != nil, !text.utf8.elementsEqual(oldValue.utf8) else { return }
            if submissionRefused { submissionRefused = false }
            if unconfirmed != nil { unconfirmed = nil }
        }
    }
    @Published private(set) var submissionRefused = false
    @Published private(set) var unconfirmed: UUID?

    var deliveryNotice: String? {
        if unconfirmed != nil { return "Check what appeared in Windows before sending this text again." }
        guard submissionRefused else { return nil }
        if text.utf8.count > HvfOrderedInputQueue.maximumBytes {
            return "Your draft is still here. Send shorter sections and check each one in Windows."
        }
        return "Couldn’t send the full text. Your draft is still here. Check Windows for partial input before sending again."
    }

    func submit(to session: HvfEngineSession) {
        guard session.keyboardDraft === self, !text.isEmpty, session.submittedKeyboardDraft == nil else { return }
        // A late receipt belongs to this attempt, even if the editor has been recreated.
        let previous = unconfirmed, attempt = UUID()
        unconfirmed = attempt
        var value = text
        let result = Self.submit(&value, to: session) { [weak self] in
            guard let self, unconfirmed == attempt else { return }
            text = ""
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
