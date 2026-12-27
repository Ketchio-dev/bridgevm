import SwiftUI

struct HvfWindowsSnapshotCard: View {
    let config: HvfEngineConfig
    @ObservedObject var session: HvfEngineSession
    var listEntries: @Sendable (URL) -> [HvfWindowsSnapshotStore.Entry]? = { bundle in
        guard FileManager.default.isReadableFile(atPath: bundle.path) else { return nil }
        return try? HvfWindowsSnapshotStore.inventory(bundle: bundle)
    }
    @Environment(\.controlActiveState) private var controlActiveState
    @State private var listedEntries: [HvfWindowsSnapshotStore.Entry]?
    @State private var distinctLabels: [String: String] = [:]
    @State private var listUnavailable = false
    @ObservedObject private var model: HvfWindowsSnapshotModel
    @State private var confirmation: HvfWindowsSnapshotModel.Confirmation?
    @State private var name = ""
    @State private var renaming: HvfWindowsSnapshotStore.Entry?
    @State private var newName = ""

    init(config: HvfEngineConfig, session: HvfEngineSession) {
        self.config = config
        self.session = session
        model = session.snapshotModel
    }

    private struct ListRequest: Equatable {
        let bundle: URL?
        let refreshID: Int
    }

    // Two UTC timestamps can display the same local second when the clocks go back.
    nonisolated static func labelsForCollisions(in entries: [HvfWindowsSnapshotStore.Entry]) -> [String: String] {
        var labels: [String: String] = [:]
        for group in Dictionary(grouping: entries, by: \.label).values where group.count > 1 {
            for entry in group { labels[entry.id] = "\(entry.label) · \(entry.id)" }
        }
        return labels
    }

    var discardWarning: String? {
        config.rollback ? "Shutdown discards changes to the system disk. A snapshot taken afterward won’t include them. Copy files you need outside the VM before shutting down." : nil
    }

    var statusText: String {
        if let status = model.status { return status }
        if session.isSuspended { return session.resumeFirstNotice }
        if session.liveSnapshotAvailable {
            if config.virtioGpu3d { return HvfLiveSnapshot.failedText("3D graphics") }
            if !config.dataDisks.isEmpty { return HvfLiveSnapshot.failedText("data disks") }
            if session.guestToolsDriveAttached { return HvfLiveSnapshot.failedText("Guest Tools drive") }
            return "Windows pauses while BridgeVM saves your open apps. To restore a snapshot, shut down Windows first."
        }
        return session.hasActiveRuntimeWork
            ? "To create or restore a snapshot, shut down Windows and wait for other VM operations to finish."
            : "Create a snapshot to save the Windows disk and boot settings."
    }

    var body: some View {
        let listRequest = ListRequest(bundle: HvfDiskGrow.bundle(config: config), refreshID: model.listRevision)
        let entries = listedEntries ?? []
        let suspended = session.isSuspended
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                // In the grouped settings form a titled field turns into a row label with a borderless
                // input; a hidden label with a prompt and a border reads as something to type into.
                TextField("Snapshot name", text: $name, prompt: Text("Snapshot name (optional)"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("bridgevm.runtime.snapshot.name")
                Button("Create Snapshot") {
                    let chosenName = name
                    model.create { [session, config] operation in
                        let notice = try await session.runSnapshot(operation, configuration: config, name: chosenName)
                        name = ""
                        return notice
                    }
                }
                .accessibilityIdentifier("bridgevm.runtime.snapshot.create")
                // The status line below says what is under way.
                if model.busy { ProgressView().controlSize(.small).accessibilityHidden(true) }
            }
            .disabled(suspended || (session.hasActiveRuntimeWork && !session.liveSnapshotAvailable) || model.busy)
            if !suspended, let discardWarning {
                Text(discardWarning)
                    .font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HvfGuestText(statusText)
                .font(.caption)
                .foregroundColor(model.failed ? .red : .secondary)
                .accessibilityIdentifier("bridgevm.runtime.snapshot.status")
            if model.checkHandle != nil {
                Button(model.exporting ? "Cancel Export" : "Cancel Check") { model.cancelCheck() }
                    .accessibilityIdentifier(model.exporting ? "bridgevm.runtime.snapshot.cancel-export" : "bridgevm.runtime.snapshot.cancel-check")
            }
            if listUnavailable {
                Text("Can’t list snapshots. Check the VM’s drive and snapshots folder, then reopen Settings.")
                    .font(.callout).foregroundStyle(.orange)
            } else if listedEntries == nil {
                ProgressView("Loading snapshots…").controlSize(.small)
            } else if entries.isEmpty {
                Text("No snapshots yet").font(.callout).foregroundStyle(.secondary)
            }
            ForEach(entries) { entry in
                let label = distinctLabels[entry.id] ?? entry.label
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    VStack(alignment: .leading, spacing: 3) {
                        if let name = entry.name {
                            Text(name)
                                .fontWeight(.medium)
                                .lineLimit(2)
                                .help(name)
                        }
                        Text(HvfWindowsSnapshotModel.dateText(entry.date) + (entry.live ? session.guestText(" · Windows running") : ""))
                            .font(entry.name == nil ? .body : .caption)
                            .foregroundStyle(entry.name == nil ? .primary : .secondary)
                            .monospacedDigit()
                        if distinctLabels[entry.id] != nil {
                            Text(verbatim: entry.id).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier(identifier("date", entry, entries))
                    HStack {
                        Button("Verify") { model.verify(entry, session: session, configuration: config) }
                            .help("Check the saved disk and boot settings without restoring the snapshot.")
                            .accessibilityLabel("Verify \(label)")
                            .accessibilityIdentifier(identifier("verify", entry, entries))
                        Button("Export…") { chooseDestination(for: entry, label: label) }
                            .help(HvfSavedSnapshotExport.scope)
                            .accessibilityLabel("Export \(label)")
                            .accessibilityIdentifier(identifier("export", entry, entries))
                        Button("Rename…") { newName = entry.name ?? ""; renaming = entry }
                            .accessibilityLabel("Rename \(label)")
                            .accessibilityIdentifier(identifier("rename", entry, entries))
                        Spacer()
                        Button("Restore…") { request(.restore, entry, label: label) }
                            .accessibilityLabel("Restore \(label)")
                            .accessibilityIdentifier(identifier("restore", entry, entries))
                            .disabled(suspended || session.hasActiveRuntimeWork)
                        // Deleting frees space while Windows runs (HvfWindowsSnapshotExecution.deleteSnapshot).
                        Button("Delete…", role: .destructive) { request(.delete, entry, label: label) }
                            .accessibilityLabel("Delete \(label)")
                            .accessibilityIdentifier(identifier("delete", entry, entries))
                    }
                }
                .disabled(model.busy)
            }
        }
        .padding(.vertical, 4)
        .task(id: listRequest) {
            let (entries, collisions) = await Task.detached(priority: .userInitiated) { [listEntries] in
                let entries = listRequest.bundle.flatMap(listEntries)
                return (entries, Self.labelsForCollisions(in: entries ?? []))
            }.value
            if !Task.isCancelled {
                listedEntries = entries
                distinctLabels = collisions
                listUnavailable = entries == nil
                if entries != nil { model.didLoadList(revision: listRequest.refreshID) }
            }
        }
        .onChange(of: controlActiveState) { _, state in
            if state == .key { model.requestListRefresh() }
        }
        .alert("Rename snapshot", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }),
               presenting: renaming) { entry in
            TextField("Snapshot name", text: $newName)
            Button("Rename") {
                if let bundle = HvfDiskGrow.bundle(config: config) { model.rename(entry.url, to: newName, bundle: bundle, session: session) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(confirmation?.title ?? "", isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
        ), titleVisibility: .visible, presenting: confirmation) { confirmation in
            Button(confirmation.action, role: .destructive) { model.confirm(confirmation) }
                .accessibilityIdentifier("bridgevm.runtime.snapshot.confirm")
            Button("Cancel", role: .cancel) {}
        } message: { confirmation in
            Text(session.guestText(confirmation.message(hasDataDisks: !config.dataDisks.isEmpty)))
        }
    }

    private func identifier(_ action: String, _ entry: HvfWindowsSnapshotStore.Entry,
                            _ entries: [HvfWindowsSnapshotStore.Entry]) -> String {
        "bridgevm.runtime.snapshot.\(action)" + (entry.id == entries.first?.id ? "" : ".\(entry.id)")
    }

    private func chooseDestination(for entry: HvfWindowsSnapshotStore.Entry, label: String) {
        let panel = NSOpenPanel()
        panel.prompt = "Export"
        panel.message = "Choose where to create a new folder for “\(label)”. \(HvfSavedSnapshotExport.scope)"
        FileSelection.present(panel, directories: true) { [session, config] folder in
            session.snapshotModel.export(entry, to: folder, session: session, configuration: config)
        }
    }

    private func request(_ operation: HvfWindowsSnapshotCommand.Operation, _ entry: HvfWindowsSnapshotStore.Entry, label: String) {
        confirmation = model.confirmation(for: operation, snapshotDate: entry.date, label: label, live: entry.live) { [session, config] operation in
            try await session.runSnapshot(operation, configuration: config, target: entry.url)
        }
    }
}
