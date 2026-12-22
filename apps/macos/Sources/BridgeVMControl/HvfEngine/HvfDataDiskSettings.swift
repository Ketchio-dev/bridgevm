import SwiftUI

/// Settings › Hardware: the VM's data disks, added and removed while Windows is shut down.
struct HvfDataDiskSettings: View {
    @ObservedObject var session: HvfEngineSession
    @State private var sizeText = "64"
    @State private var message: String?
    @State private var removing: String?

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
            let editable = session.libraryPreferencesEditable
            VStack(alignment: .leading, spacing: 6) {
                ForEach(names, id: \.self) { name in
                    HStack {
                        Text(Self.title(name))
                        Spacer()
                        Text(HvfDataDisks.bytes(HvfDataDisks.url(name, bundlePath: saved.bundlePath)).map(HvfDiskGrow.gibText) ?? "File missing")
                            .foregroundStyle(.secondary)
                        Button("Remove…") { removing = name }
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
                }
                Text(note(editable: editable)).font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("bridgevm.runtime.data-disk.status")
            }
            .confirmationDialog(removing.map { "Remove \(Self.title($0).lowercased())?" } ?? "",
                isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                titleVisibility: .visible, presenting: removing) { name in
                Button("Move to Trash", role: .destructive) { message = session.removeDataDisk(name) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Windows no longer has this drive, and its file, with everything on it, moves to the Trash.")
            }
            .alert("Data disks", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("OK") { message = nil }
            } message: {
                Text(message ?? "")
            }
        }
    }

    private func note(editable: Bool) -> String {
        if !editable { return session.settingsWait(HvfDataDisks.stopFirst) }
        return "Windows shows each data disk as another drive, and Guest Tools formats a new one the next time Windows starts. Disks use Mac storage only as Windows writes to them. Snapshots don’t include data disks."
    }
}

/// A new disk's drive letter, or a disk Windows started without, over the VM display.
struct HvfDataDiskNoticeView: View {
    @ObservedObject var session: HvfEngineSession

    var body: some View {
        if let text = session.dataDiskNotice {
            HvfNoticeStrip(identifier: "bridgevm.storage.data-disk", title: "data disk notice",
                           announcement: text, dismiss: { session.dataDiskNotice = nil }) {
                Text(text)
            }
        }
    }
}
