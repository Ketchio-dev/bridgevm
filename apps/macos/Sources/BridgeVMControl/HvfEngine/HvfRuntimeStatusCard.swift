import SwiftUI

/// What the runtime reports, in Advanced Controls. The VM's actions and notices are on its dashboard.
struct HvfRuntimeStatusCard: View {
    @ObservedObject var session: HvfEngineSession
    let stateText: String
    let stateIdentifier: String

    var body: some View {
        LibraryCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 24) {
                    infoItem("State", stateText, stateIdentifier)
                    HvfRuntimeHeartbeatItem(heartbeat: session.heartbeat)
                    infoItem("Events", "\(session.events.count)", "bridgevm.windows.runtime.events")
                }
                if let failure = session.runtimeFailureText {
                    Text(failure).font(.callout).foregroundStyle(.red).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier(HvfRuntimeAccessibilityState.failureIdentifier)
                }
            }
            .padding(6)
        } label: {
            Label("Status", systemImage: "waveform.path.ecg")
        }
    }

    private func infoItem(_ label: String, _ value: String, _ identifier: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundColor(.secondary)
            Text(value).font(.body.monospaced()).accessibilityIdentifier(identifier)
        }
    }
}
