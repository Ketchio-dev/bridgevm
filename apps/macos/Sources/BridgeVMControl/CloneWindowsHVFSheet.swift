import SwiftUI

struct CloneWindowsHVFSheet: View {
    @ObservedObject var library: LibraryModel
    let config: VMConfig
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var storageDir: URL?
    @State private var includeSnapshots = true
    @State private var snapshotNote: String?

    init(library: LibraryModel, config: VMConfig) {
        self.library = library
        self.config = config
        _name = State(initialValue: Self.suggestedName(for: config.name))
    }

    var sourceID: String? { library.disambiguatingID(for: config) }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Duplicate Virtual Machine").font(.title2.bold())
            HStack(spacing: 12) {
                LibraryVMEmblem(engine: config.engineKind, compact: true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Original VM").font(.caption).foregroundStyle(.secondary)
                    Text(config.name).font(.headline).lineLimit(2).truncationMode(.middle)
                        .help(config.name)
                    if let sourceID {
                        Text("VM ID: \(sourceID)").font(.caption.monospaced()).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("bridgevm.clone.source")
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Name for the duplicate").font(.callout.weight(.medium))
                TextField("Name for the duplicate", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("bridgevm.clone.name")
                if VMLibrary.normalizedVMName(name) == nil {
                    Text(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                         ? "Enter a name for the duplicate." : "Use a shorter name and remove any line breaks or control characters.")
                        .font(.caption).foregroundStyle(.red)
                }
            }
            HStack {
                Text("Location").font(.callout.weight(.medium))
                VMStorageLocation(folder: $storageDir)
            }
            Toggle("Include snapshots", isOn: $includeSnapshots)
                .accessibilityIdentifier("bridgevm.clone.snapshots")
            VStack(alignment: .leading, spacing: 6) {
                Text(config.isLinux
                    ? "The duplicate gets its own disk and boot settings. The original VM doesn’t change."
                    : "The duplicate gets its own disk, boot settings and a new TPM. The original VM doesn’t change.")
                if !includeSnapshots {
                    Text("The duplicate starts with the current disks and no snapshot history.")
                } else if let snapshotNote {
                    Text(snapshotNote)
                }
                if config.rollbackEnabled == true {
                    Text("Discard changes at shutdown stays on. The duplicate starts from the original system disk, not the temporary copy.")
                }
                if !HvfDataDisks.names(config.dataDisks).isEmpty {
                    Text("The duplicate gets its own copies of data disks in the VM’s folder. Any missing disk stays missing.")
                }
                if config.sharedFolder != nil {
                    Text("The duplicate won’t share the original VM’s Mac folder.")
                }
                Text(config.isLinux
                    ? "Both have the same host name, machine ID and SSH keys until you change them in Linux."
                    : "Sign in with your Windows password the first time. Your PIN won’t work. If BitLocker or device encryption is on, have the recovery key ready.")
            }
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Duplicate") {
                    library.cloneWindowsHVF(config, name: name, storageDir: storageDir, includeSnapshots: includeSnapshots)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(VMLibrary.normalizedVMName(name) == nil)
                .accessibilityIdentifier("bridgevm.clone.confirm")
            }
        }
        .padding(22)
        .frame(width: 480, alignment: .leading)
        .task { snapshotNote = await Task.detached { [config] in Self.snapshotNote(for: config) }.value }
    }

    nonisolated static func snapshotNote(for config: VMConfig) -> String? {
        guard !config.isLinux,
              HvfWindowsSnapshotStore.list(bundle: URL(fileURLWithPath: config.bundlePath)).contains(where: \.live) else { return nil }
        return "In the duplicate, snapshots taken while Windows was running won’t restore open apps."
    }

    private static func suggestedName(for source: String) -> String {
        let suffix = " Copy"
        var prefix = String(source.prefix(VMLibrary.maximumVMNameCharacters - suffix.count))
        while !prefix.isEmpty {
            if let name = VMLibrary.normalizedVMName(prefix + suffix) { return name }
            prefix.removeLast()
        }
        return "Windows Copy"
    }
}
