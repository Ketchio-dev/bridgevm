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
            // Restart and Pause wrap the bar, so their messages show under it, not in an icon's column.
            HvfRestartControl(session: session, identifier: "bridgevm.dashboard.runtime") { restartEnabled, restart in
                HvfPauseControl(session: session, identifier: "bridgevm.dashboard.runtime") { pauseEnabled, paused, pause in
                    actionBar(restartEnabled: restartEnabled, restart: restart,
                              pauseEnabled: pauseEnabled, paused: paused, pause: pause)
                }
            }
            if runtimeActive && session.config.rollback {
                Label(HvfRollback.shutdownWarning,
                      systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if session.stopWait != nil || session.forceStopTarget != nil {
                // Full width under the actions: inside the Shut Down icon's column the sentence wrapped
                // into a narrow block and pushed Restart and Pause aside.
                HvfForceStopControl(session: session, identifier: "bridgevm.dashboard.runtime") { EmptyView() }
            }
            if session.isSuspending {
                Label(session.suspendLabel, systemImage: "moon.zzz")
                    .accessibilityIdentifier("bridgevm.dashboard.runtime.suspend-progress")
                Text(HvfSuspend.savingAdvice).font(.caption).foregroundStyle(.secondary)
            } else if let pending = session.runtimePendingWorkText {
                Label(pending, systemImage: "hourglass").font(.caption).foregroundStyle(.secondary)
            }
            if let failure = session.runtimeFailureText {
                Text(failure).font(.callout).foregroundStyle(.red).textSelection(.enabled)
                HvfDiscardSuspendedStateButton(session: session, library: library, config: config)
                HvfStartRemedyButton(session: session, library: library, config: config,
                                     openSettings: showSettings ?? {}, openAdvanced: showAdvanced)
            }
            if let unsaved = session.hostSettingsSaveMessage {
                Label(unsaved, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
            HvfDashboardNotices(session: session)
        }
        .environment(\.hvfLinuxGuest, session.isLinuxGuest)
        // Not up to three seconds later, at the model's next poll: until then a stopped VM offered Open Display.
        .onChange(of: session.hasActiveRuntimeWork) { _, active in if !active { model.refreshStatus() } }
        .onChange(of: session.runtimeStartupWorkerPending) { wasPending, isPending in
            guard wasPending, !isPending else { return }
            if let failure = session.guiStartFailureText { model.statusNote = failure }
            model.refreshStatus()
        }
    }

    func actionBar(restartEnabled: Bool, restart: @escaping () -> Void,
                   pauseEnabled: Bool, paused: Bool, pause: @escaping () -> Void) -> some View {
        LibraryDashboardActionBar(library: library, config: config, runtimeActive: runtimeActive,
            lifecycleBusy: session.runtimeStartupWorkerPending || session.hasPendingRuntimeMutation
                || library.fileOperationTitle(for: config.slug) != nil,
            open: { LibraryDashboardPrimaryAction.perform(config: config, model: model, library: library) },
            showAdvanced: session.isLinuxGuest ? nil : showAdvanced, showSettings: showSettings) {
            LibraryDashboardRuntimeStopControl(config: config, model: model, library: library,
                session: session, runtimeActive: runtimeActive, lifecycleBusy: lifecycleBusy)
            if runtimeActive {
                Button("Restart", systemImage: "arrow.counterclockwise", action: restart)
                    .disabled(!restartEnabled || lifecycleBusy)
                    .help("Restart")
                    .accessibilityIdentifier("bridgevm.dashboard.runtime.restart")
                let title = HvfPauseControl<EmptyView>.title(paused: paused)
                Button(title, systemImage: HvfPauseControl<EmptyView>.symbol(paused: paused), action: pause)
                    .disabled(!pauseEnabled || lifecycleBusy)
                    .help(title)
                    .accessibilityIdentifier("bridgevm.dashboard.runtime.pause")
            }
        }
    }

    private var runtimeActive: Bool {
        // A snapshot or another change to the disk or TPM is made on a stopped VM.
        !session.runnerDiedWithoutCleanup && !session.hasPendingRuntimeMutation && (model.running || session.hasActiveRuntimeWork)
    }
    private var lifecycleBusy: Bool {
        session.runtimeStartupWorkerPending || session.connectionState == .stopping || session.pause == .suspending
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
