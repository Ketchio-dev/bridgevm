import SwiftUI

struct RetainedRuntimeControlView: View {
    let config: VMConfig
    @ObservedObject var session: HvfEngineSession
    let dismiss: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(config.name).font(.title2.bold())
                Text("This VM is no longer in your library, but BridgeVM kept its controls here.")
                    .foregroundColor(.secondary)
                Text(LibraryRetainedControlDescriptor.runtime(config: config, session: session).statusLabel)
                RetainedRuntimeHeartbeatText(heartbeat: session.heartbeat)
                if session.connectionState != .stopped {
                    RetainedRuntimeStopControl(session: session)
                } else {
                    Button("Dismiss", action: dismiss)
                        .accessibilityIdentifier("bridgevm.retained.runtime.dismiss")
                }
                // The same bounded event lines as the dashboard's Guest Tools activity, not Swift's debug form.
                Text(HvfEventFeedText.render(session.events))
                    .font(.caption.monospaced())
            }
            .padding(20)
        }
    }
}

struct RetainedRuntimeStopControl: View {
    @ObservedObject var session: HvfEngineSession
    @State private var message: String?

    var body: some View {
        HvfForceStopControl(session: session, identifier: "bridgevm.retained.runtime", spacing: 6) {
            Button("Shut Down") {
                HvfRuntimeStopAction.perform(
                    session: session,
                    requestStop: { $0.stopOwned(expectedToken: $1.token) },
                    report: { message = $0 },
                    refresh: {})
            }
            .accessibilityIdentifier("bridgevm.retained.runtime.stop")
            if let message {
                Text(message).font(.caption).foregroundColor(.secondary)
            }
        }
    }
}
