import SwiftUI

/// A Linux VM's installer ISO: attached read-only from where the user keeps it, until removed here.
struct HvfInstallerISOSetting: View {
    @ObservedObject var session: HvfEngineSession
    @State private var message: String?

    var body: some View {
        if session.persistsLibraryPreferences {
            let path = session.config.installerISO
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Installer ISO")
                    Spacer()
                    Text(path.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "None")
                        .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(path ?? "")
                    if path != nil {
                        Button("Remove") { message = session.applyInstallerISO(nil) }
                            .accessibilityLabel("Remove the installer ISO")
                            .accessibilityIdentifier("bridgevm.runtime.installer-iso.remove")
                    }
                    Button("Choose…") {
                        FileSelection.choose(directories: false, extensions: ["iso"]) { message = session.applyInstallerISO($0.path) }
                    }
                    .accessibilityLabel("Choose an installer ISO")
                    .accessibilityIdentifier("bridgevm.runtime.installer-iso.choose")
                }
                .disabled(!session.canChange(.machine))
                Text("The VM starts from its disk. It starts the ISO only while nothing is installed on the disk.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .settingAlert("Installer ISO", $message)
        }
    }
}

extension HvfEngineSession {
    /// Only the VM's settings change; the ISO file itself is never touched.
    func applyInstallerISO(_ path: String?,
        publish: RegistrationPublish = { VMRegistrationWriter.commit($0, to: $1) }) -> String? {
        if let path {
            guard VMLibrary.isReadableRegularFile(path) else { return guestText(CreateFailure.isoUnreadable) }
            guard VMLibrary.isInstallerISO(path) else { return "Choose an ISO file with a Linux installer for ARM64 (aarch64)." }
        }
        let previous = config.installerISO
        let message = saveLibraryPreference("Installer ISO", machine: true, publish: publish) { $0.isoPath = path }
        if config.installerISO != previous { bootFailureNotice.reset() }
        return message
    }
}
