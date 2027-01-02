import SwiftUI

extension HvfEngineSession {
    /// Resume can follow a pending Pause, but another Pause must wait for the resume acknowledgement.
    var pauseToggleAvailable: Bool { pause.showsResume || (pause == .running && pauseAvailable) }
}

/// Pause or Resume for one VM, with the probe's answer under it when Pause did not happen.
@MainActor
struct HvfPauseControl<Content: View>: View {
    @ObservedObject var session: HvfEngineSession
    let identifier: String
    private let content: (_ enabled: Bool, _ paused: Bool, _ press: @escaping () -> Void) -> Content
    @State private var resultMessage: String?

    init(session: HvfEngineSession, identifier: String,
         @ViewBuilder content: @escaping (_ enabled: Bool, _ paused: Bool, _ press: @escaping () -> Void) -> Content) {
        _session = ObservedObject(wrappedValue: session)
        self.identifier = identifier; self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            content(session.pauseToggleAvailable, session.pause.showsResume) {
                guard session.pauseToggleAvailable else { return }
                resultMessage = session.togglePause().message
            }
            if let text = session.pauseNotice ?? resultMessage {
                HvfGuestText(text).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(identifier + ".pause-status")
            }
        }
        .onChange(of: session.pause) { _, _ in resultMessage = nil }
    }

    /// A menu item has nowhere to show why its request was refused.
    static func tell(_ message: String?) {
        guard let message else { return }
        let alert = NSAlert()
        alert.messageText = message
        alert.runModal()
    }

    static func title(paused: Bool) -> String { paused ? "Resume" : "Pause" }
    static func symbol(paused: Bool) -> String { paused ? "play.fill" : "pause.fill" }
}

/// A library row's run state; a paused VM shows as paused.
@MainActor
struct LibraryVMRunState: View {
    let text: String
    let color: Color
    let session: HvfEngineSession?
    let dot: CGFloat

    var body: some View {
        if let session { Observed(session: session, text: text, color: color, dot: dot) }
        else { Self.row(text, color, dot) }
    }

    @ViewBuilder fileprivate static func row(_ text: String, _ color: Color, _ dot: CGFloat) -> some View {
        Circle().fill(color).frame(width: dot, height: dot)
        Text(text).foregroundStyle(.primary)
    }

    private struct Observed: View {
        @ObservedObject var session: HvfEngineSession
        let text: String
        let color: Color
        let dot: CGFloat

        var body: some View {
            if session.pause == .running { LibraryVMRunState.row(text, color, dot) }
            else { LibraryVMRunState.row(session.pause == .suspending ? "Suspending" : "Paused", .yellow, dot) }
        }
    }
}

/// The library's Pause or Resume item for a running VM's menu.
@MainActor
struct HvfPauseMenuItem: View {
    @ObservedObject var session: HvfEngineSession

    var body: some View {
        let paused = session.pause.showsResume
        if session.pauseToggleAvailable {
            Button {
                if session.pauseToggleAvailable { session.togglePause() }
            } label: {
                Label(paused ? "Resume" : "Pause", systemImage: paused ? "play.fill" : "pause.fill")
            }
            .accessibilityIdentifier("bridgevm.library.vm.pause")
        }
    }
}

extension FBLayerView {
    /// Only give the guest the keyboard back if Resume or its overlay had focus.
    func dismissPausedOverlay(_ overlay: NSView?) {
        guard let overlay else { return }
        let focused = (window?.firstResponder as? NSView)?.isDescendant(of: overlay) == true
        overlay.removeFromSuperview()
        if focused { window?.makeFirstResponder(self) }
    }
}

/// A paused VM's display: the last frame dimmed, and Resume in the middle. It takes every click,
/// and the session ignores keys and pointer input until the guest runs again.
@MainActor
struct HvfPausedDisplayOverlay: View {
    @ObservedObject var session: HvfEngineSession
    /// The second display leaves this to the VM window, which is open whenever it is.
    var announces = true

    var body: some View {
        if session.pause.holdsInput {
            ZStack {
                Color.black.opacity(0.55)
                VStack(spacing: 12) {
                    if session.pause == .suspending {
                        if let percent = session.suspendMemoryPercent, percent < 100 {
                            ProgressView(value: Double(percent), total: 100)
                                .frame(maxWidth: 220).tint(.white).accessibilityHidden(true)
                        } else {
                            ProgressView().accessibilityHidden(true)
                        }
                    } else {
                        Button { _ = session.requestResume() } label: {
                            Label("Resume", systemImage: "play.fill").font(.title2)
                        }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                        .disabled(!session.pause.showsResume)
                        .accessibilityIdentifier("bridgevm.display.resume")
                    }
                    Text(label).font(.headline).foregroundStyle(.white)
                    if session.pause == .suspending {
                        Text(HvfSuspend.savingAdvice)
                            .font(.callout).foregroundStyle(.white.opacity(0.85))
                            .multilineTextAlignment(.center)
                    }
                    if let notice = session.pauseNotice {
                        HvfGuestText(notice).font(.callout).foregroundStyle(.white.opacity(0.85))
                    }
                }
            }
            .environment(\.colorScheme, .dark) // Resume's label stays light on the dimmed screen in an inactive window.
            .contentShape(Rectangle())
            .onTapGesture {}
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("bridgevm.display.paused")
            // VoiceOver sees the display only as a picture: a pause the user didn't ask for (a full drive) or a
            // Resume that didn't happen is said once, as the strips over the display say theirs.
            .onAppear { announce(session.pauseNotice) }
            .onChange(of: session.pauseNotice) { _, notice in announce(notice) }
        }
    }

    private func announce(_ notice: String?) {
        if announces, let notice { HvfNoticeAnnouncement.post(session.guestText(notice)) }
    }

    private var label: String {
        switch session.pause {
        case .pausing: return "Pausing…"
        case .resuming: return "Resuming…"
        case .suspending: return session.suspendLabel
        case .paused, .running: return "Paused"
        }
    }
}
