import SwiftUI

struct HvfRuntimeStatusCard: View {
    @ObservedObject var session: HvfEngineSession
    let ready: Bool
    let stateText: String
    let stateIdentifier: String
    let refusal: String?
    let start: () -> Void

    var body: some View {
        LibraryCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Button(action: start) {
                        Label(session.runtimeStartupWorkerPending ? "Preparing…" : "Start", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled((session.hasActiveRuntimeWork && !session.runnerDiedWithoutCleanup) || session.runtimeStartupWorkerPending || !ready)
                    .accessibilityIdentifier("bridgevm.windows.runtime.start")
                    HvfRuntimeStatusStopControl(session: session)
                    HvfRestartControl(session: session, identifier: "bridgevm.windows.runtime") { enabled, press in
                        Button(action: press) { Label("Restart", systemImage: "arrow.counterclockwise") }
                            .disabled(!enabled).controlSize(.large)
                            .accessibilityIdentifier("bridgevm.windows.runtime.restart")
                    }
                    HvfPauseControl(session: session, identifier: "bridgevm.windows.runtime") { enabled, paused, press in
                        Button(action: press) {
                            Label(HvfPauseControl<EmptyView>.title(paused: paused),
                                  systemImage: HvfPauseControl<EmptyView>.symbol(paused: paused))
                        }
                        .disabled(!enabled).controlSize(.large)
                        .accessibilityIdentifier("bridgevm.windows.runtime.pause")
                    }
                    if let pending = session.runtimePendingWorkText {
                        ProgressView().controlSize(.small).accessibilityLabel(pending)
                        Text(pending).font(.callout).foregroundStyle(.secondary)
                    }
                }
                HvfRuntimeStatusMessages(session: session, refusal: refusal)
                HStack(spacing: 24) {
                    infoItem("State", stateText, stateIdentifier)
                    HvfRuntimeHeartbeatItem(heartbeat: session.heartbeat)
                    infoItem("Events", "\(session.events.count)", "bridgevm.windows.runtime.events")
                }
            }
            .padding(6)
        } label: {
            Label("Runtime status", systemImage: "play.circle")
        }
    }

    private func infoItem(_ label: String, _ value: String, _ identifier: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundColor(.secondary)
            Text(value).font(.body.monospaced()).accessibilityIdentifier(identifier)
        }
    }
}

struct HvfRuntimeStatusStopControl: View {
    @ObservedObject var session: HvfEngineSession
    @State private var message: String?

    var body: some View {
        HvfForceStopControl(session: session, identifier: "bridgevm.windows.runtime") {
            Button {
                HvfRuntimeStopAction.perform(session: session,
                    requestStop: { $0.stopOwned(expectedToken: $1.token) },
                    report: { message = $0 }, refresh: {})
            } label: { Label("Shut Down", systemImage: "stop.fill") }
            .disabled(!presentation.isEnabled).controlSize(.large)
            .help(presentation.guidance).accessibilityHint(presentation.guidance)
            .accessibilityIdentifier("bridgevm.windows.runtime.stop")
            if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
        }
    }

    private var presentation: HvfRuntimeStopPresentation {
        .make(runtimeActive: session.connectionState != .stopped || session.mayHaveOwnedWork,
              lifecycleBusy: session.runtimeStartupWorkerPending || session.connectionState == .stopping,
              ownsRuntime: session.ownedProcessIdentity != nil)
    }
}

struct HvfRuntimeStatusMessages: View {
    @ObservedObject var session: HvfEngineSession
    let refusal: String?

    private var failureText: String? { refusal ?? session.runtimeFailureText }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(failureText ?? "No startup error")
                .font(.callout).foregroundColor(failureText == nil ? Color.secondary : Color.red).textSelection(.enabled)
                .accessibilityIdentifier(HvfRuntimeAccessibilityState.failureIdentifier(failureText))
            HvfBootFailureNoticeView(notice: session.bootFailureNotice)
            HvfSharedMemoryNoticeView(session: session)
            HvfKeepAwakeNoticeView(power: session.sleepPrevention, runtime: session.sleepPreventionID)
            HvfAgentSilenceNoticeView(notice: session.agentSilenceNotice)
            HvfGuestToolsAction(session: session)
            HvfShareRootNoticeView(notice: session.shareRootNotice)
            HvfDiskSyncNoticeView(notice: session.diskSyncNotice)
            HvfLowSpaceNoticeView(notice: session.lowSpaceNotice)
            HvfMicrophoneNoticeView(session: session)
            HvfAgentUpdateNoticeView(notice: session.agentUpdateNotice)
            HvfClipboardImageNoticeView(notice: session.clipboardImageNotice)
            HvfPortForwardNoticeView(notice: session.portForwardNotice)
            HvfAudioNoticeView(notice: session.audioNotice)
            HvfGuestLinkNoticeView(notice: session.guestLinkNotice)
            HvfGuestPrintNoticeView(notice: session.printNotice)
        }
    }
}
