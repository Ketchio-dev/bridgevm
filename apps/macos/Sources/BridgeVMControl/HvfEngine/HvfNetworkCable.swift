import SwiftUI

/// A live cable change leaves the VM's saved network adapter and forwarding rules alone.
struct HvfNetworkCable: View {
    @ObservedObject var session: HvfEngineSession
    @ObservedObject var notice: HvfPortForwardNotice

    var body: some View {
        let reconnect = notice.disconnected
        let boot = session.guestBoot
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Network cable")
                Spacer()
                if notice.cableRequestedAt != nil { ProgressView().controlSize(.small) }
                Button(reconnect ? "Reconnect" : "Disconnect") {
                    session.setNetworkConnected(reconnect, boot: boot)
                }
                .disabled(!session.canChangeNetworkCable)
                .accessibilityLabel(reconnect ? "Reconnect network cable" : "Disconnect network cable")
                .accessibilityIdentifier("bridgevm.runtime.network.cable")
            }
            Text(notice.cableFailure ?? (reconnect
                ? "Disconnected. The network reconnects when you start the VM again."
                : "Disconnecting interrupts network connections and port forwarding until you reconnect or restart the VM."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

extension HvfEngineSession {
    var canChangeNetworkCable: Bool {
        config.virtioNet && pauseAvailable && pause == .running && !guestAsleep && !driveDisconnected
            && restartRequest == nil && portForwardNotice.cableRequestedAt == nil
    }

    func setNetworkConnected(_ connected: Bool, boot: Int) {
        guard boot == guestBoot, canChangeNetworkCable, portForwardNotice.disconnected == connected else { return }
        guard appendVMMControl(connected ? "NETLINK up" : "NETLINK down") else {
            portForwardNotice.cableFailure = "Couldn’t send the network change to the VM. Try again in a moment."
            return
        }
        portForwardNotice.requestCableChange(at: ownedStartNow())
    }
}
