import SwiftUI

/// A command or shell line for Guest Tools. SwiftUI leaves collapsed content out of the accessibility tree, so the
/// label is a stable button that automation can press to open it.
struct HvfRuntimeGuestCommand: View {
    @Binding var ctlInput: String
    let sendCtl: () -> Void
    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            HStack(spacing: 10) {
                TextField("CLIPGET, CLIPSET ..., or guest shell command", text: $ctlInput)
                    .onSubmit(sendCtl)
                    .textFieldStyle(.roundedBorder).font(.body.monospaced()).accessibilityIdentifier("bridgevm.runtime.ctl.input")
                Button("Send", action: sendCtl)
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
