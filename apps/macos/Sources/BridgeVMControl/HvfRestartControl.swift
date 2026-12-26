import AppKit
import SwiftUI

/// Restart for one VM. With the guest agent Windows restarts itself, and Linux gets the power button; otherwise the user confirms a
/// Reset, which restarts the VM at once, as after a power cut. The confirmation belongs to the guest
/// boot it was asked for: the session drops it when that boot ends, which closes the dialog.
@MainActor
struct HvfRestartControl<Content: View>: View {
    @ObservedObject var session: HvfEngineSession
    let identifier: String
    private let content: (_ enabled: Bool, _ press: @escaping () -> Void) -> Content
    /// This control asked; another control on the same session shows nothing.
    @State private var asked = false
    @State private var resultMessage: String?

    init(session: HvfEngineSession, identifier: String,
         @ViewBuilder content: @escaping (_ enabled: Bool, _ press: @escaping () -> Void) -> Content) {
        _session = ObservedObject(wrappedValue: session)
        self.identifier = identifier; self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            content(session.pauseAvailable) { press() }
            if let text = session.restartStatus(resultMessage) {
                Text(text).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(identifier + ".restart-status")
            }
        }
        .onChange(of: session.restartRequest) { _, _ in resultMessage = nil }
        .onChange(of: session.guestBoot) { _, _ in resultMessage = nil }
        .confirmationDialog(title, isPresented: confirming, titleVisibility: .visible,
                            presenting: session.resetConfirmation) { confirmation in
            if confirmation.prompt == .windowsHasNotRestarted {
                Button("Request Restart Again") { resultMessage = session.requestWindowsRestart().message }
                    .accessibilityIdentifier(identifier + ".restart-again")
            }
            Button("Reset", role: .destructive) { resultMessage = session.requestReset().message }
                .accessibilityIdentifier(identifier + ".confirm-reset")
            Button("Cancel", role: .cancel) { session.cancelResetConfirmation() }
        } message: { confirmation in
            Text(session.restartConfirmationMessage(confirmation.prompt))
        }
    }

    private var title: String { session.guestText(Self.title(session.resetConfirmation?.prompt ?? .agentUnavailable)) }

    static func title(_ prompt: HvfResetPrompt) -> String {
        prompt == .windowsHasNotRestarted ? "Windows hasn’t restarted yet" : "Reset this VM?"
    }

    private var confirming: Binding<Bool> {
        Binding(get: { asked && session.resetConfirmation != nil },
                set: { if !$0 { asked = false } })
    }

    private func press() {
        resultMessage = nil
        let outcome = session.requestRestart()
        if case .needsResetConfirmation = outcome { asked = true } else { resultMessage = outcome.message }
    }

    static func message(_ prompt: HvfResetPrompt, linux: Bool = false, discardChanges: Bool = false) -> String {
        let reset = "Reset turns the VM off and on again right away. You will lose any unsaved work."
        switch prompt {
        case .agentUnavailable:
            return "Guest Tools isn’t ready to restart Windows. " + reset
        case .windowsHasNotRestarted where linux:
            return HvfRestartRequest.windowsAsked.message(linux: true, discardChanges: discardChanges) + " " + reset
        case .windowsHasNotRestarted:
            return "Check the VM display for apps blocking the restart. " + reset
        }
    }
}

extension HvfEngineSession {
    func restartStatus(_ result: String?) -> String? {
        guard stopWait == nil, connectionState != .stopping else { return nil }
        return result ?? restartRequest?.kind.message(linux: isLinuxGuest, discardChanges: config.rollback) ?? restartNotice
    }

    func restartConfirmationMessage(_ prompt: HvfResetPrompt) -> String {
        HvfRestartControl<EmptyView>.message(prompt, linux: isLinuxGuest, discardChanges: config.rollback)
    }

    /// Restart from a menu: the dashboard's Reset confirmation as an alert, which `present` shows.
    func restartFromMenu(tell: @escaping @MainActor (String?) -> Void,
                         present: (NSAlert, @escaping @MainActor (NSApplication.ModalResponse) -> Void) -> Void) {
        let outcome = requestRestart()
        guard case let .needsResetConfirmation(prompt) = outcome else {
            if case let .refused(message) = outcome { tell(message) }
            return
        }
        let alert = NSAlert()
        alert.messageText = guestText(HvfRestartControl<EmptyView>.title(prompt))
        alert.informativeText = restartConfirmationMessage(prompt)
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Reset").hasDestructiveAction = true
        if prompt == .windowsHasNotRestarted { alert.addButton(withTitle: "Request Restart Again") }
        present(alert) { [self] response in
            switch response {
            case .alertSecondButtonReturn: tell(requestReset().message)
            case .alertThirdButtonReturn: tell(requestWindowsRestart().message)
            default: cancelResetConfirmation()
            }
        }
    }
}

/// The library's Restart item for a running VM.
struct HvfRestartMenuItem: View {
    @ObservedObject var session: HvfEngineSession

    var body: some View {
        if session.pauseAvailable {
            Button("Restart", systemImage: "arrow.counterclockwise") {
                session.restartFromMenu(tell: HvfPauseControl<EmptyView>.tell) { alert, then in then(alert.runModal()) }
            }
            .accessibilityIdentifier("bridgevm.library.vm.restart")
        }
    }
}
