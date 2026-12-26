import Combine
import SwiftUI

/// Guest tools updates. The probe installs the app's copy of the guest agent over an older one
/// (agent_console/agent_update.rs). A confirmed update on a temporary disk goes away
/// with that copy. The VM bundle’s `metadata/agent-update.json` records the last attempt.
enum HvfAgentUpdate {
    /// One ID per app launch, shared across starts and resumes.
    static let session = UUID().uuidString.lowercased()

    /// The runner's update options for a library VM; `assetsDir` holds the app's agent files.
    static func runnerArguments(bundlePath: String, assetsDir: String) -> [String] {
        ["--helper-agent-update", assetsDir,
         "--helper-agent-update-marker", bundlePath + "/metadata/agent-update.json",
         "--helper-agent-update-session", session]
    }

    /// The one line the user sees for a probe result, or nil for other lines. A retry needs a new
    /// app launch (`session`), so the text does not say "Restart": that button restarts Windows.
    static func notice(for line: String, temporary: Bool = false) -> String? {
        let prefix = "BVAGENT UPDATE "
        guard line.hasPrefix(prefix) else { return nil }
        switch line.dropFirst(prefix.count).prefix(while: { $0 != " " }) {
        case "ok": return temporary ? "Guest Tools updated on the temporary disk. Shutdown discards this update." : "Guest Tools updated successfully."
        case "skipped" where line.hasPrefix(prefix + "skipped reason=no-task "):
            return "BridgeVM skipped this Guest Tools update because it couldn’t find the BridgeVM Guest Agent scheduled task. You can keep using Windows."
        case "skipped" where line.hasPrefix(prefix + "skipped reason=not-admin "):
            return "BridgeVM skipped this Guest Tools update because the agent lacks administrator rights. You can keep using Windows."
        case "failed" where line.hasPrefix(prefix + "failed reason=no-ready "):
            return "Guest Tools haven’t answered yet. If they stay disconnected, quit and reopen BridgeVM."
        case "failed": return "BridgeVM couldn’t confirm the Guest Tools update. Quit and reopen BridgeVM to try again."
        case "rolled-back": return "The new Guest Tools couldn’t start, so BridgeVM restored the previous version. Quit and reopen BridgeVM to try again."
        default: return nil
        }
    }
}

/// The latest update result of this run; cleared when the session resets.
@MainActor
final class HvfAgentUpdateNotice: ObservableObject {
    @Published private(set) var text: String?

    func consume(_ event: BvAgentEvent, temporary: Bool = false) {
        guard case let .unknown(raw) = event else { return }
        let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
        if let notice = HvfAgentUpdate.notice(for: line, temporary: temporary), notice != text { text = notice }
    }

    func reset() {
        if text != nil { text = nil }
    }
}
