import SwiftUI

/// The whole dashboard observes the same session as its runtime controls.
struct LibraryDashboardObservedRuntime: View {
    @ObservedObject var session: HvfEngineSession
    let detail: LibraryDashboardDetail

    var body: some View {
        var dashboard = detail
        dashboard.runtimeState = LibraryDashboardRuntimeState(session: session, observedRunning: detail.model.running)
        dashboard.runtimeFailure = session.runtimeFailureText
        dashboard.ownedRunGraphics = session.ownedRunGraphics
        return dashboard
    }
}

enum LibraryDashboardRuntimeState: Equatable {
    case stopped, starting, booting, running, paused, suspending, suspended, stopping, working, failed

    @MainActor init(session: HvfEngineSession, observedRunning: Bool) {
        if session.hasPendingRuntimeStart { self = .starting; return }
        if session.connectionState == .stopping { self = .stopping; return }
        if session.hasPendingRuntimeMutation { self = .working; return }
        if session.runtimeFailureText != nil { self = .failed; return }
        if session.pause == .suspending { self = .suspending; return }
        if session.pause.holdsInput { self = .paused; return }
        switch session.connectionState {
        case .connected: self = .running
        case .booting: self = session.isLinuxGuest ? .running : .booting // no agent says when Linux is up
        // A stop or cleanup that failed (a missed deadline, an unconfirmed cleanup), not a boot.
        case .timedOut: self = .failed
        case .stopping: self = .stopping
        case .stopped:
            if session.process?.isRunning == true || session.ownedProcessIdentity != nil { self = .booting }
            else if session.guiStartOperation == nil && session.lastOwnedExit == nil && observedRunning { self = .running }
            else { self = session.isSuspended ? .suspended : .stopped }
        }
    }

    var title: String {
        switch self {
        case .stopped: "Stopped"
        case .starting: "Preparing to start"
        case .booting: "Booting Windows"
        case .running: "Running"
        case .paused: "Paused"
        case .suspending: "Suspending"
        case .suspended: "Suspended"
        case .stopping: "Shutting down"
        case .working: "Working"
        case .failed: "Needs attention"
        }
    }

    var color: Color {
        switch self {
        case .stopped, .suspended: .secondary
        case .running: .green
        case .paused: .yellow
        case .failed: .red
        default: .orange
        }
    }

    func note(_ text: String) -> String? {
        text.isEmpty || Self.transientNotes.contains(text) ? nil : text
    }

    // These action acknowledgements are superseded by the observed state above.
    static let transientNotes: Set<String> = [
        "Running", "VM exited", "Starting VM…", "Stop requested.", "The VM is already stopping.",
        "The VM has already stopped."
    ]
}
