import SwiftUI

/// Rollback mode: each session runs on APFS copies of the Windows disk and UEFI variables in `metadata/rollback`
/// (the VMM's managed/runtime.rs), and the runner deletes them when Windows shuts down. The VM's own disk is only
/// read, so a crash or power loss can't leave it half changed. The copies last through a Windows restart and a
/// suspend.
enum HvfRollback {
    static func directory(bundlePath: String) -> URL {
        URL(fileURLWithPath: bundlePath).appendingPathComponent("metadata/rollback", isDirectory: true)
    }

    /// `BVROLLBACK failed: <reason>`: nothing ran, because Windows would have kept its changes.
    static func failedText(_ line: String) -> String {
        line.contains("can't clone files")
            ? "The drive that holds this VM isn’t APFS, so BridgeVM can’t discard changes there. Turn off Discard changes at shutdown in Settings, then start Windows again."
            : "BridgeVM couldn’t prepare the disk copy for discarding changes. Free up space on the drive that holds the VM, or turn off Discard changes at shutdown in Settings, then start Windows again."
    }
}

struct HvfRollbackToggle: View {
    @ObservedObject var session: HvfEngineSession
    @Binding var isOn: Bool
    @State private var message: String?

    /// A suspended Windows continues on the disk it was suspended with.
    var isDisabled: Bool {
        session.isSuspended || (session.persistsLibraryPreferences && !session.libraryPreferencesEditable)
    }

    var body: some View {
        Toggle("Discard changes at shutdown", isOn: Binding(get: { isOn }, set: update))
            .accessibilityIdentifier("bridgevm.runtime.rollback")
            .disabled(isDisabled)
            .alert("Discard changes at shutdown", isPresented: Binding(
                get: { message != nil }, set: { if !$0 { message = nil } }
            )) {
                Button("OK") { message = nil }
            } message: {
                Text(message ?? "")
            }
        Text(isOn
            ? "When Windows shuts down, its disk goes back to how it was at the start, including files saved in Windows. Restarting Windows keeps changes. Shared folders and data disks aren’t affected."
            : "Windows keeps its changes.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private func update(_ enabled: Bool) {
        let result = session.applyRollbackToggle(enabled)
        isOn = result.isOn
        message = result.message
    }
}

extension HvfEngineSession {
    /// What the toggle shows afterwards, plus any message.
    func applyRollbackToggle(_ enabled: Bool,
        publish: RegistrationPublish = { VMRegistrationWriter.commit($0, to: $1) }) -> (isOn: Bool, message: String?) {
        guard persistsLibraryPreferences else { return (enabled, nil) }
        if isSuspended { return (config.rollback, HvfSuspend.resumeFirst) }
        let message = saveLibraryPreference("Discard changes", publish: publish) {
            $0.rollbackEnabled = enabled ? true : nil
        }
        let saved = config.libraryContext?.config
        // What a killed session left; with the mode off no start clears it.
        if let saved, saved.rollbackEnabled != true { HvfRollback.discardCopies(bundlePath: saved.bundlePath) }
        return (saved?.rollbackEnabled ?? false, message)
    }
}

extension HvfRollback {
    static func discardCopies(bundlePath: String) {
        try? FileManager.default.removeItem(at: directory(bundlePath: bundlePath))
    }
}
