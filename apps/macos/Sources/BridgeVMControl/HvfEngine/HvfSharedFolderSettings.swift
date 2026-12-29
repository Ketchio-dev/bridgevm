import SwiftUI

struct HvfSharedFolderDirection: View {
    @Binding var toWindowsOnly: Bool

    var body: some View {
        Picker("Direction", selection: $toWindowsOnly) {
            Text("Both ways").tag(false)
            Text("Mac to Windows only").tag(true)
        }
        .accessibilityLabel("Shared folder direction")
    }
}

/// Shared-folder controls of the runtime view. For a library VM, turning sharing off, choosing a
/// folder, Return in either field, and runtime-view Start save the visible pair in vm.json.
struct HvfSharedFolderSettings: View {
    @ObservedObject var session: HvfEngineSession
    @Binding var enabled: Bool
    @Binding var hostDir: String
    @Binding var guestDir: String
    @Binding var toWindowsOnly: Bool
    @State private var message: String?
    var commit: (() -> Void)? = nil
    @FocusState private var focusedField: Field?
    private enum Field { case host, guest }

    private var linux: Bool { session.isLinuxGuest }
    var caption: String {
        if !linux && toWindowsOnly {
            return "New and changed Mac files are copied to Windows. Windows edits stay in Windows. Deleting a file on either side leaves the other copy in place."
        }
        guard linux else { return "Files sync both ways. Windows can delete or replace files in the shared folder on your Mac. If you choose another Mac folder, files already in the Windows folder are copied to it. To keep them apart, enter a new Windows folder too." }
        guard session.isSuspended else { return HvfLinuxGuest.sharedFolderText }
        return "To resume Linux, match the saved session’s sharing setting (on or off). If it was on, we recommend choosing the same folder."
    }

    /// Also while suspended: Linux continues only with sharing as it was, which a restored snapshot can
    /// need turned on or off again.
    var isDisabled: Bool { !session.canChange(.saved) }
    /// The visible pair, or nil while either half is still empty.
    var draft: HvfSharedFolderSelection? {
        hostDir.isEmpty || guestDir.isEmpty ? nil
            : HvfSharedFolderSelection(hostPath: hostDir, guestPath: guestDir, toWindowsOnly: toWindowsOnly)
    }

    // A refused edit or a change in another window can leave a different pair on screen.
    var savedHostPath: String? {
        guard enabled, let saved = session.config.libraryContext?.config.sharedFolder,
              saved == draft, saved.hostPath.hasPrefix("/"),
              !saved.guestPath.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return saved.hostPath
    }

    func revealSharedFolder() -> String? {
        guard let path = savedHostPath else { return "Save the shared folder before showing it in Finder." }
        return session.revealSharedFolder(at: path)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            editor.disabled(isDisabled)
            if enabled, session.persistsLibraryPreferences {
                Button("Show in Finder", systemImage: "folder") { message = revealSharedFolder() }
                    .accessibilityLabel("Show shared Mac folder in Finder")
                    .accessibilityIdentifier("bridgevm.runtime.share.host.reveal")
                    .disabled(savedHostPath == nil)
                if !linux {
                    additionalFolders
                    if session.connectionState != .stopped {
                        HvfRecentFolderCopies(session: session)
                    }
                }
            }
        }
        .onChange(of: focusedField) { old, _ in if old != nil { commitDraft() } }
        .settingAlert("Shared folder settings", $message)
    }

    private var additionalFolders: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            HStack {
                Text("Additional Mac folders").font(.headline)
                Spacer()
                Button("Add Folder…", systemImage: "folder.badge.plus", action: addFolder)
                    .accessibilityIdentifier("bridgevm.runtime.share.add")
                    .disabled(isDisabled || savedHostPath == nil)
            }
            Text("These folders copy from Mac to Windows only. Removing a folder or turning sharing off clears the selection and leaves the files on both sides.")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(session.config.additionalWindowsFolders, id: \.guestPath) { folder in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: folder.hostPath).help(folder.hostPath)
                        Text(verbatim: folder.guestPath).foregroundStyle(.secondary).help(folder.guestPath)
                    }
                    .font(.callout).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    Spacer()
                    Button { message = session.revealSharedFolder(at: folder.hostPath) } label: {
                        Image(systemName: "folder")
                    }
                    .accessibilityLabel("Show \(folder.name) in Finder").help("Show in Finder")
                    Button { message = session.removeWindowsFolder(folder) } label: {
                        Image(systemName: "minus.circle")
                    }
                    .accessibilityLabel("Remove \(folder.name)").help("Stop copying this folder")
                    .disabled(isDisabled)
                }
            }
        }
    }

    private func addFolder() {
        #if canImport(AppKit)
        guard let saved = draft, savedHostPath != nil else { return }
        FileSelection.choose(directories: true) { url in
            guard savedHostPath != nil, draft == saved else {
                message = "The shared folder changed. Check it and add the folder again."
                return
            }
            message = session.addWindowsFolder(url)
        }
        #endif
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Share a folder", isOn: Binding(get: { enabled }, set: setEnabled))
                    .accessibilityIdentifier("bridgevm.runtime.share.enabled")
                    .help(session.persistsLibraryPreferences ? "The folder you choose while the VM is stopped is saved for future starts." : "")
                if enabled && !linux {
                    HvfSharedFolderDirection(toWindowsOnly: Binding(get: { toWindowsOnly }, set: { value in
                        toWindowsOnly = value
                        if draft != nil { commitDraft() }
                    }))
                    .accessibilityIdentifier("bridgevm.runtime.share.direction")
                }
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
            toWindowsOnly = saved.toWindowsOnly
        }
    }
}
