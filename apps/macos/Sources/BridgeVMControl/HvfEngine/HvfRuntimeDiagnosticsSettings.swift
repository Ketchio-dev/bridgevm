import SwiftUI

/// A command or shell line for Guest Tools. SwiftUI leaves collapsed content out of the accessibility tree, so the
/// label is a stable button that automation can press to open it.
struct HvfRuntimeGuestCommand: View {
    let sendCtl: (String) -> Bool
    @State private var ctlInput = ""
    @State private var editor = HvfDraftEditor()
    @State private var expanded = false

    private func submit() {
        if editor.canSend(ctlInput), sendCtl(ctlInput) { ctlInput = "" }
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            HStack(spacing: 10) {
                HvfDraftField(text: $ctlInput, editor: editor, prompt: "CLIPGET, CLIPSET ..., or guest shell command",
                              identifier: "bridgevm.runtime.ctl.input", monospaced: true, submit: submit)
                Button("Send", action: submit)
                    .disabled(ctlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty).accessibilityIdentifier("bridgevm.runtime.ctl.send")
            }
            .padding(.top, 8)
        } label: {
            Button("Send a command to Guest Tools") { expanded.toggle() }
                .buttonStyle(.plain)
                .accessibilityIdentifier("bridgevm.runtime.diagnostics.toggle")
        }
    }
}
