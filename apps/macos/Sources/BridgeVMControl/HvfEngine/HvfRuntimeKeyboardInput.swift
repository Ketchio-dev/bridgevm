import SwiftUI

struct HvfRuntimeKeyboardInput: View {
    @ObservedObject var session: HvfEngineSession
    @ObservedObject private var draft: HvfKeyboardDraft

    init(session: HvfEngineSession) {
        self.session = session
        draft = session.keyboardDraft
    }

    private var draftPending: Bool { session.submittedKeyboardDraft != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                // The legacy onCommit also fires on focus loss, which must never resend a draft.
                TextField("Text to send to Windows", text: $draft.text)
                    .onSubmit(submit)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("bridgevm.runtime.keyboard.input")
                Button("Send", action: submit)
                    .disabled(draft.text.isEmpty || draftPending)
                    .accessibilityLabel("Send text to Windows")
                    .accessibilityIdentifier("bridgevm.runtime.keyboard.send")
                    .help("When BridgeVM uses paste to send text, it replaces the contents of the Windows clipboard.")
            }
            if !session.isLinuxGuest && HvfTextInputPlan.needsPasteOnLegacyInput(draft.text) {
                Text("If BridgeVM pastes this text, it replaces what’s on the Windows clipboard even when Share clipboard is off.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if draftPending {
                Label("Waiting for Windows to confirm input…", systemImage: "clock")
                    .font(.callout).foregroundStyle(.secondary)
                    .accessibilityIdentifier("bridgevm.runtime.keyboard.pending")
            } else if draft.unconfirmed != nil || draft.submissionRefused {
                Label {
                    Text(draft.unconfirmed != nil
                         ? "Check what appeared in Windows before sending this text again."
                         : "Couldn’t send the text. Check the VM connection and try again. Your draft is still here.")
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

    private func submit() { draft.submit(to: session) }
}
