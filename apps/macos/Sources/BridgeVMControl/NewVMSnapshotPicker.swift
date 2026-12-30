import SwiftUI

/// Open only the selected VM's snapshots folder. Another VM may live on a sleeping drive.
struct NewVMSnapshotPicker: View {
    let machines: [VMConfig]
    let root: URL
    @Binding var draft: NewVMDraft
    @State private var selected: String
    @Environment(\.dismiss) private var dismiss

    init(machines: [VMConfig], root: URL, preferred: String?, draft: Binding<NewVMDraft>) {
        self.machines = machines
        self.root = root
        _draft = draft
        _selected = State(initialValue: machines.first(where: { $0.slug == preferred })?.slug ?? machines.first?.slug ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Choose a snapshot").font(.title2.bold()).accessibilityAddTraits(.isHeader)
            Picker("Source VM", selection: $selected) {
                let counts = Dictionary(grouping: machines, by: \.name)
                ForEach(machines, id: \.slug) { vm in
                    Text(counts[vm.name]?.count == 1 ? vm.name : "\(vm.name) · \(vm.slug)").tag(vm.slug)
                }
            }
            .accessibilityIdentifier("bridgevm.create.snapshot.vm")
            if let source = machines.first(where: { $0.slug == selected }),
               let vm = HvfEngineConfig.libraryVM(source, rootURL: root) {
                SavedDisks(bundle: URL(fileURLWithPath: source.bundlePath, isDirectory: true)) { entry in
                    draft.useSnapshot(entry, of: vm)
                    dismiss()
                }
                .id(source.bundlePath)
            } else {
                Text("This VM is unavailable. Choose another VM.")
            }
            Text("The new VM gets its own disk and boot settings. Networking, clipboard and folder sharing start off.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .frame(width: 420, alignment: .leading).padding(20)
    }

    private struct SavedDisks: View {
        let bundle: URL
        let select: (HvfWindowsSnapshotStore.Entry) -> Void
        @State private var list = HvfWindowsSnapshotCard.SnapshotList()
        @FocusState private var searching: Bool
        @State private var failed = false
        @State private var labels: [String: String] = [:]

        var body: some View {
            VStack(alignment: .leading, spacing: 8) {
                if let entries = list.entries {
                    if entries.isEmpty {
                        Text("Take a snapshot in this VM’s Settings first.")
                    } else {
                        let matches = list.matches
                        TextField("Search snapshots by name or ID", text: $list.query)
                            .textFieldStyle(.roundedBorder)
                            .focused($searching)
                            .onAppear { searching = true }
                            .accessibilityIdentifier("bridgevm.create.snapshot.search")
                            .onSubmit {
                                if matches.count == 1, let only = matches.first { select(only) }
                            }
                        List(matches) { entry in
                            Button {
                                select(entry)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    let title = labels[entry.id] ?? entry.label
                                    Text(title).lineLimit(2).help(title)
                                    Text(entry.live ? "Taken while running · Disk copy only" : "Disk and boot settings")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("bridgevm.create.snapshot.pick.\(entry.id)")
                        }
                        .listStyle(.bordered)
                        .frame(height: 180)
                        .overlay { if matches.isEmpty { Text("No matching snapshots.") } }
                    }
                } else if failed {
                    Text("BridgeVM can’t read this VM’s snapshots. Check its drive and try again.")
                } else {
                    ProgressView("Looking for snapshots…").controlSize(.small)
                }
            }
            .task {
                let (entries, collisions) = await Task.detached(priority: .userInitiated) { [bundle] in
                    let entries = HvfWindowsSnapshotStore.availableEntries(bundle)
                    return (entries, HvfWindowsSnapshotCard.labelsForCollisions(in: entries ?? []))
                }.value
                guard !Task.isCancelled else { return }
                labels = collisions
                failed = entries == nil
                list.refresh(entries)
            }
        }
    }
}
