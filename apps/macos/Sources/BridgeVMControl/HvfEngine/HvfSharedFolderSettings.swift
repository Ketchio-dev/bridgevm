import SwiftUI

/// Shared-folder controls of the runtime view. For a library VM, turning sharing off, choosing a
/// folder, Return in either field, and runtime-view Start save the visible pair in vm.json.
struct HvfSharedFolderSettings: View {
    @ObservedObject var session: HvfEngineSession
    @Binding var enabled: Bool
    @Binding var hostDir: String
    @Binding var guestDir: String
    @State private var message: String?
    var commit: (() -> Void)? = nil
    @FocusState private var focusedField: Field?
    private enum Field { case host, guest }

    private var linux: Bool { session.isLinuxGuest }
    var caption: String {
        guard linux else { return "Files sync both ways. Windows can delete or replace files in the shared folder on your Mac." }
        guard session.isSuspended else { return HvfLinuxGuest.sharedFolderText }
        return "To resume Linux, match the saved session’s sharing setting (on or off). If it was on, we recommend choosing the same folder."
    }

    /// Also while suspended: Linux continues only with sharing as it was, which a restored snapshot can
    /// need turned on or off again.
    var isDisabled: Bool { !session.canChange(.saved) }
    /// The visible pair, or nil while either half is still empty.
    var draft: HvfSharedFolderSelection? {
        hostDir.isEmpty || guestDir.isEmpty ? nil : HvfSharedFolderSelection(hostPath: hostDir, guestPath: guestDir)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Share a folder", isOn: Binding(get: { enabled }, set: setEnabled))
                    .accessibilityIdentifier("bridgevm.runtime.share.enabled")
                    .help(session.persistsLibraryPreferences ? "The folder you choose while the VM is stopped is saved for future starts." : "")
                Text(caption)
                    .font(.caption).foregroundStyle(.secondary)
            }
            if enabled {
                // In the grouped settings form a titled field also draws its title as a row label, so
                // each field hides it; the title still names the field for VoiceOver.
                HStack {
                    Text("Mac folder").frame(width: 110, alignment: .leading)
                    TextField("Mac folder", text: $hostDir, prompt: Text("Choose a folder or enter its full path"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .font(.body.monospaced())
                        .accessibilityIdentifier("bridgevm.runtime.share.host")
                        .focused($focusedField, equals: .host)
                        .onSubmit(commitDraft)
                    Button(action: chooseHost) { Image(systemName: "folder") }
                        .accessibilityIdentifier("bridgevm.runtime.share.host.choose")
                        .accessibilityLabel("Choose Mac folder")
                        .help("Choose a Mac folder to share")
                }
                if !linux { HStack {
                    Text("Windows folder").frame(width: 110, alignment: .leading)
                    TextField("Windows folder", text: $guestDir, prompt: Text("C:\\bridgevm-share"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .font(.body.monospaced()).accessibilityIdentifier("bridgevm.runtime.share.guest")
                        .focused($focusedField, equals: .guest)
                        .onSubmit(commitDraft)
                } }
            }
        }
        .disabled(isDisabled)
        .onChange(of: focusedField) { old, _ in if old != nil { commitDraft() } }
        .settingAlert("Shared folder settings", $message)
    }

    /// Turning sharing on only reveals the fields; nothing is shared until a folder is chosen.
    func setEnabled(_ on: Bool) {
        enabled = on
        if on, draft == nil { return }
        if let commit { commit() }
        else if !on { apply(nil) } else if let draft { apply(draft) }
    }

    func commitDraft() {
        if let commit { commit(); return }
        if enabled, let draft { apply(draft) }
    }

    private func chooseHost() {
        #if canImport(AppKit)
        FileSelection.choose(directories: true) { url in
            hostDir = url.path
            commitDraft()
        }
        #endif
    }

    /// A saved or refused stop shows vm.json's pair; a refused selection stays a visible draft.
    private func apply(_ requested: HvfSharedFolderSelection?) {
        let result = session.applySharedFolderSelection(requested)
        message = result.message
        if requested != nil, result.selection != requested { return }
        enabled = result.selection != nil
        if let saved = result.selection {
            hostDir = saved.hostPath
            guestDir = saved.guestPath
        }
    }
}
