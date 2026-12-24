import SwiftUI

struct LibraryDashboardRuntimeControls: View {
    let config: VMConfig
    @ObservedObject var model: ControlModel
    @ObservedObject var library: LibraryModel
    @ObservedObject var session: HvfEngineSession
    let showAdvanced: () -> Void
    var showSettings: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Open Display stays available while Windows shuts down: the window is where an app
            // asking to save, or holding up the shutdown, shows (HvfGuestStopCommand's advice).
            LibraryDashboardActionBar(library: library, config: config, runtimeActive: runtimeActive,
                lifecycleBusy: session.runtimeStartupWorkerPending || library.fileOperationTitle(for: config.slug) != nil,
                open: { LibraryDashboardPrimaryAction.perform(config: config, model: model, library: library) },
                showAdvanced: session.isLinuxGuest ? nil : showAdvanced, showSettings: showSettings) {
                LibraryDashboardRuntimeStopControl(config: config, model: model, library: library,
                    session: session, runtimeActive: runtimeActive, lifecycleBusy: lifecycleBusy)
                HvfRestartControl(session: session, identifier: "bridgevm.dashboard.runtime") { enabled, press in
                    if runtimeActive {
                        Button("Restart", systemImage: "arrow.counterclockwise", action: press)
                            .disabled(!enabled || lifecycleBusy)
                            .help("Restart")
                            .accessibilityIdentifier("bridgevm.dashboard.runtime.restart")
                    }
                }
                HvfPauseControl(session: session, identifier: "bridgevm.dashboard.runtime") { enabled, paused, press in
                    if runtimeActive {
                        let title = HvfPauseControl<EmptyView>.title(paused: paused)
                        Button(title, systemImage: HvfPauseControl<EmptyView>.symbol(paused: paused), action: press)
                            .disabled(!enabled || lifecycleBusy)
                            .help(title)
                            .accessibilityIdentifier("bridgevm.dashboard.runtime.pause")
                    }
                }
            }
            if session.stopWait != nil || session.forceStopTarget != nil {
                // Full width under the actions: inside the Shut Down icon's column the sentence wrapped
                // into a narrow block and pushed Restart and Pause aside.
                HvfForceStopControl(session: session, identifier: "bridgevm.dashboard.runtime") { EmptyView() }
            }
            if let pending = session.runtimePendingWorkText {
                Label(pending, systemImage: "hourglass").font(.caption).foregroundStyle(.secondary)
            }
            if let failure = session.runtimeFailureText {
                Text(failure).font(.callout).foregroundStyle(.red).textSelection(.enabled)
                HvfDiscardSuspendedStateButton(session: session, library: library, config: config)
            }
            if let unsaved = session.hostSettingsSaveMessage {
                Label(unsaved, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
            HvfBootFailureNoticeView(notice: session.bootFailureNotice)
            HvfLowSpaceNoticeView(notice: session.lowSpaceNotice)
            HvfSharedMemoryNoticeView(session: session)
            HvfKeepAwakeNoticeView(power: session.sleepPrevention, runtime: session.sleepPreventionID)
            HvfAgentSilenceNoticeView(notice: session.agentSilenceNotice)
            HvfGuestToolsAction(session: session)
            HvfShareRootNoticeView(notice: session.shareRootNotice)
            HvfDiskSyncNoticeView(notice: session.diskSyncNotice)
            HvfPortForwardNoticeView(notice: session.portForwardNotice)
            HvfAudioNoticeView(notice: session.audioNotice)
            HvfMicrophoneNoticeView(session: session)
            HvfAgentUpdateNoticeView(notice: session.agentUpdateNotice)
            HvfClipboardImageNoticeView(notice: session.clipboardImageNotice)
            HvfGuestLinkNoticeView(notice: session.guestLinkNotice)
            HvfGuestPrintNoticeView(notice: session.printNotice)
        }
        .environment(\.hvfLinuxGuest, session.isLinuxGuest)
        .onChange(of: session.runtimeStartupWorkerPending) { wasPending, isPending in
            guard wasPending, !isPending else { return }
            if let failure = session.guiStartFailureText { model.statusNote = failure }
            model.refreshStatus()
        }
    }

    private var runtimeActive: Bool { !session.runnerDiedWithoutCleanup && (model.running || session.hasActiveRuntimeWork) }
    private var lifecycleBusy: Bool {
        session.runtimeStartupWorkerPending || session.connectionState == .stopping
    }
}

struct LibraryDashboardRuntimeStopControl: View {
    let config: VMConfig
    @ObservedObject var model: ControlModel
    @ObservedObject var library: LibraryModel
    @ObservedObject var session: HvfEngineSession
    let runtimeActive: Bool
    let lifecycleBusy: Bool

    /// The shut-down wait and Force Stop show under the whole action bar (LibraryDashboardRuntimeControls),
    /// not in this icon's column.
    var body: some View {
        if runtimeActive {
            Button("Shut Down", systemImage: "stop.fill") {
                LibraryDashboardPrimaryAction.stop(config: config, model: model, library: library)
            }
            .disabled(!presentation.isEnabled)
            .help(presentation.isEnabled ? "Shut Down" : "Shut Down: \(presentation.guidance)")
            .accessibilityHint(presentation.guidance)
            .accessibilityIdentifier("bridgevm.dashboard.runtime.stop")
        }
    }
}

extension LibraryDashboardRuntimeStopControl {
    var presentation: HvfRuntimeStopPresentation {
        .make(runtimeActive: runtimeActive, lifecycleBusy: lifecycleBusy,
              ownsRuntime: session.ownedProcessIdentity != nil)
    }
}
