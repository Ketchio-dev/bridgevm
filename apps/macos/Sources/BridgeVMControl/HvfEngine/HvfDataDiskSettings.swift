import SwiftUI

/// Settings › Disk: the VM's data disks, added and removed while the VM is shut down.
struct HvfDataDiskSettings: View {
    @ObservedObject var session: HvfEngineSession
    @State private var sizeText = "64"
    @State private var message: String?
    @State private var removing: (name: String, action: HvfDataDisks.Removal)?

    private var saved: VMConfig? { session.config.libraryContext?.config }
    private var names: [String] { HvfDataDisks.names(saved?.dataDisks) }
    private var size: Int? {
        Int(sizeText.trimmingCharacters(in: .whitespaces)).flatMap { HvfDataDisks.sizeRange.contains($0) ? $0 : nil }
    }

    static func title(_ name: String) -> String {
        "Data disk " + (name.firstMatch(of: #/[0-9]+/#).map { String($0.0) } ?? name)
    }

    var body: some View {
        if let saved {
            let editable = session.machineSettingsEditable
            VStack(alignment: .leading, spacing: 6) {
                ForEach(names, id: \.self) { name in
                    HStack {
                        Text(Self.title(name))
                        Spacer()
                        Text(HvfDataDisks.bytes(HvfDataDisks.url(name, bundlePath: saved.bundlePath)).map(LibraryDiskUsage.sizeText) ?? "Missing: \(name)")
                            .foregroundStyle(.secondary)
                        Button("Export…") {
                            let source = HvfDataDisks.url(name, bundlePath: saved.bundlePath)
                            guard let identity = HvfDataDisks.removal(at: source), identity != .forget else {
                                message = HvfDataDisks.unavailable
                                return
                            }
                            FileSelection.choose(directories: true) { folder in
                                session.exportDataDisk(name, identity: identity, to: folder)
                            }
                        }
                        .disabled(!editable)
                        .accessibilityLabel("Export \(Self.title(name).lowercased())")
                        .accessibilityIdentifier("bridgevm.runtime.data-disk.export.\(name)")
                        Button("Remove…") {
                            let url = HvfDataDisks.url(name, bundlePath: saved.bundlePath)
                            if let action = HvfDataDisks.removal(at: url) { removing = (name, action) }
                            else { message = HvfDataDisks.unavailable }
                        }
                            .disabled(!editable)
                            .accessibilityLabel("Remove \(Self.title(name).lowercased())")
                            .accessibilityIdentifier("bridgevm.runtime.data-disk.remove.\(name)")
                    }
                }
                if names.count < HvfDataDisks.maximum {
                    HStack(spacing: 8) {
                        Text("New data disk")
                        Spacer()
                        TextField("New data disk size", text: $sizeText)
                            .labelsHidden().textFieldStyle(.roundedBorder).frame(width: 64)
                            .accessibilityLabel("New data disk size in GiB")
                            .accessibilityIdentifier("bridgevm.runtime.data-disk.size")
                        Text("GiB")
                        Button("Add Disk") { if let size { message = session.addDataDisk(gib: size) } }
                            .disabled(size == nil)
                            .accessibilityIdentifier("bridgevm.runtime.data-disk.add")
                    }
                    .disabled(!editable)
                    Button("Import Data Disk…") {
                        FileSelection.choose(directories: false, extensions: ["raw"]) { source in
                            session.importDataDisk(source, for: saved)
                        }
                    }
                    .disabled(!editable)
                    .help("Attach an independent copy of a saved RAW data disk. The original file stays in place.")
                    .accessibilityIdentifier("bridgevm.runtime.data-disk.import")
                }
                if let status = session.dataDiskTransferStatus {
                    HStack {
                        Text(status).font(.callout).fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("bridgevm.runtime.data-disk.export-status")
                        if let handle = session.dataDiskExport {
                            Button("Cancel Export") { handle.cancel() }
                        } else if let handle = session.dataDiskImport {
                            Button("Cancel Import") { handle.cancel() }
                        }
                    }
                }
                Text(note(editable: editable)).font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("bridgevm.runtime.data-disk.status")
            }
            .confirmationDialog(removing.map { "Remove \(Self.title($0.name).lowercased())?" } ?? "",
                isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                titleVisibility: .visible, presenting: removing) { disk in
                Button(disk.action == .forget ? "Forget Missing Disk" : "Move to Trash", role: .destructive) {
                    message = session.removeDataDisk(disk.name, action: disk.action)
                }
                Button("Cancel", role: .cancel) {}
            } message: { disk in
                if disk.action == .forget {
                    Text("“\(disk.name)” is missing. To keep this disk, cancel and restore the file to the VM’s disks folder. Forgetting it removes it from Settings without moving any files.")
                } else {
                    Text("The VM loses this drive. The disk file, with everything on it, moves to the Trash.")
                }
            }
            .settingAlert("Data disks", $message)
        }
    }

    private func note(editable: Bool) -> String {
        if session.dataDiskImport != nil { return "The original RAW file stays in place." }
        if session.dataDiskExport != nil { return "The original disk stays attached to this VM." }
        if !editable { return session.isSuspended ? session.resumeFirstNotice : session.settingsWait(session.guestText(HvfDataDisks.stopFirst)) }
        let directory = URL(fileURLWithPath: session.config.targetDiskPath).deletingLastPathComponent()
        return Self.newDiskNote(linux: session.isLinuxGuest, directory: directory)
    }

    static func newDiskNote(linux: Bool, directory: URL) -> String {
        let sparse = (try? directory.resourceValues(forKeys: [.volumeSupportsSparseFilesKey]))?.volumeSupportsSparseFiles
        let setup: String
        if linux { setup = "Use Linux’s disk utility to partition and format the new drive after startup." }
        else if sparse == false { setup = "Set up the new blank disk in Windows Disk Management." }
        else { setup = "Guest Tools can format a new blank disk the next time Windows starts." }
        let allocation = sparse == false ? "This drive uses the full disk size immediately. " : ""
        return allocation + setup + " Snapshots don’t include data disks."
    }
}
