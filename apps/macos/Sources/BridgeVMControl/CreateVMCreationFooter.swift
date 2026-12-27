import SwiftUI

struct CreateVMCreationFooter: View {
    let working: Bool
    var downloadPercent: Int? = nil
    /// False once the new VM is being saved, or after Cancel.
    let canCancel: Bool
    let cancelling: Bool
    let error: String
    let failureCode: String
    let canCreate: Bool
    /// What Create still needs (NewVMDraft.hint).
    let hint: String?
    let cancel: () -> Void
    let create: () -> Void
    let recoveryAvailable: Bool
    let recover: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !error.isEmpty {
                Text(error).font(.caption).foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(Self.errorIdentifier(failureCode))
                    .padding(.horizontal, 20).padding(.top, 10)
            }
            HStack(spacing: 10) {
                if working {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text(status).monospacedDigit().font(.caption).foregroundStyle(.secondary)
                } else if let hint {
                    Text(hint).font(.caption)
                        .accessibilityIdentifier("bridgevm.create.hint")
                }
                Spacer()
                Button("Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .disabled(!canCancel)
                    .accessibilityIdentifier("bridgevm.create.cancel")
                primaryAction
            }
            .padding(20)
        }
    }
}

extension CreateVMCreationFooter {
    /// The end-to-end harness reads the failure code from the identifier. VoiceOver never
    /// reads identifiers, so it reads only the message.
    static func errorIdentifier(_ code: String) -> String {
        code.isEmpty ? "bridgevm.create.error" : "bridgevm.create.error.\(code)"
    }

    private var status: String {
        if cancelling { return "Canceling…" }
        return downloadPercent.map { "Downloading Windows drivers… \($0)%" } ?? "Preparing VM files…"
    }

    var primaryAction: some View {
        Button(recoveryAvailable ? "Load Saved VM" : (working ? "Creating…" : "Create"),
               action: recoveryAvailable ? recover : create)
            .keyboardShortcut(.defaultAction)
            .disabled(recoveryAvailable ? working : !canCreate)
            .accessibilityIdentifier(recoveryAvailable ? "bridgevm.create.recover" : "bridgevm.create.commit")
    }
}
