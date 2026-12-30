import SwiftUI

struct HvfWindowsSnapshotCard: View {
    let config: HvfEngineConfig
    @ObservedObject var session: HvfEngineSession
    var listEntries: @Sendable (URL) -> [HvfWindowsSnapshotStore.Entry]? = { bundle in
        guard FileManager.default.isReadableFile(atPath: bundle.path) else { return nil }
        return try? HvfWindowsSnapshotStore.inventory(bundle: bundle)
    }
    @Environment(\.controlActiveState) private var controlActiveState
    @State private var snapshots = SnapshotList()
    @State private var distinctLabels: [String: String] = [:]
    @State private var listUnavailable = false
    @ObservedObject private var model: HvfWindowsSnapshotModel
    @State private var confirmation: HvfWindowsSnapshotModel.Confirmation?
    @State private var name = ""
    @State private var renaming: HvfWindowsSnapshotStore.Entry?
    @State private var newName = ""

    private let newVM: ((HvfWindowsSnapshotStore.Entry) -> Void)?

    init(config: HvfEngineConfig, session: HvfEngineSession,
         newVM: ((HvfWindowsSnapshotStore.Entry) -> Void)? = nil) {
        self.config = config
        self.session = session
        self.newVM = newVM
        model = session.snapshotModel
    }

    private struct ListRequest: Equatable {
        let bundle: URL?
        let refreshID: Int
    }

    struct SnapshotList {
        typealias Entry = HvfWindowsSnapshotStore.Entry
        private(set) var entries: [Entry]?
        var query = ""

        var matches: [Entry] {
            let entries = entries ?? []
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty else { return entries }
            return entries.filter { $0.name?.localizedStandardContains(term) == true || $0.id.localizedStandardContains(term) }
        }

        mutating func refresh(_ updated: [Entry]?) {
            // Keep searches across focus changes and checks, but reveal newly saved snapshots.
            if !query.isEmpty {
                let knownIDs = Set((entries ?? []).map(\.id))
                let incoming = updated ?? []
                if incoming.isEmpty || incoming.contains(where: { !knownIDs.contains($0.id) }) { query = "" }
            }
            entries = updated
        }

        func identifier(_ action: String, _ entry: Entry) -> String {
            // The unsuffixed automation target is the newest snapshot, never the first search result.
            "bridgevm.runtime.snapshot.\(action)" + (entry.id == entries?.first?.id ? "" : ".\(entry.id)")
        }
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
        if let progress = model.diskStatus { return progress }
        if let status = model.status { return status }
        if session.isSuspended { return session.resumeFirstNotice }
        if session.liveSnapshotAvailable {
            if let blocker = session.liveSnapshotBlocker { return blocker }
            return "Windows pauses while BridgeVM saves your open apps. To restore a snapshot, shut down Windows first."
        }
        return session.hasActiveRuntimeWork
            ? "To create or restore a snapshot, shut down Windows and wait for other VM operations to finish."
            : "Create a snapshot to save the Windows disk and boot settings."
    }

    var body: some View {
        let listRequest = ListRequest(bundle: HvfDiskGrow.bundle(config: config), refreshID: model.listRevision)
        let matches = snapshots.matches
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
                    announceResult(of: model.create { [session, config] operation in
                        let notice = try await session.runSnapshot(operation, configuration: config, name: chosenName)
                        name = ""
                        return notice
                    })
                }
                .accessibilityIdentifier("bridgevm.runtime.snapshot.create")
                // The status line below says what is under way.
                if model.busy { ProgressView().controlSize(.small).accessibilityHidden(true) }
            }
            .disabled(suspended || (session.hasActiveRuntimeWork && !session.liveSnapshotAvailable) || model.busy)
            if config.libraryContext != nil {
                HStack {
                    Button("Export Current Disk…") {
                        let panel = NSOpenPanel()
                        panel.prompt = "Export"
                        panel.message = "Choose where to save a new folder with the current system disk and boot settings. No memory, TPM state or data disks are included."
                        FileSelection.present(panel, directories: true) { [session, config] folder in
                            announceResult(of: session.snapshotModel.exportCurrent(to: folder, session: session, configuration: config))
                        }
                    }
                    .disabled(!session.machineSettingsEditable || model.busy)
                    .accessibilityIdentifier("bridgevm.runtime.snapshot.export-current")
                    Text("Shut down first. No snapshot needed.").font(.caption).foregroundStyle(.secondary)
                }
            }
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
            } else if snapshots.entries == nil {
                ProgressView("Loading snapshots…").controlSize(.small)
            } else if snapshots.entries?.isEmpty == true {
                Text("No snapshots yet").font(.callout).foregroundStyle(.secondary)
            } else {
                searchField
                if matches.isEmpty {
                    Text("No matching snapshots").font(.callout).foregroundStyle(.secondary)
                        .accessibilityIdentifier("bridgevm.runtime.snapshot.search.empty")
                }
            }
            ForEach(matches) { entry in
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
                        if let saved = entry.hardware {
                            Text("Saved with \(saved.description).")
                                .font(.caption).foregroundStyle(saved.differs(from: config) ? Color.orange : Color.secondary)
                            if saved.differs(from: config) {
                                Text("Match these settings before restoring to resume your open apps.")
                                    .font(.caption).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        if distinctLabels[entry.id] != nil || !snapshots.query.isEmpty {
                            Text(verbatim: entry.id).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier(snapshots.identifier("date", entry))
                    if let saved = entry.hardware, saved.differs(from: config), session.persistsLibraryPreferences {
                        Button("Use \(saved.description)") {
                            model.useResources(saved, session: session)
                            announceResult(of: nil)
                        }
                        .help("Change only the VM’s CPU count and memory. Its current disk stays in place.")
                        .accessibilityLabel("Use \(saved.description) from \(label)")
                        .accessibilityIdentifier(snapshots.identifier("resources", entry))
                        .disabled(!session.machineSettingsEditable)
                    }
                    HStack {
                        Button("Verify") { announceResult(of: model.verify(entry, session: session, configuration: config)) }
                            .help("Check the disk, boot settings and any saved session with checksums before restoring.")
                            .accessibilityLabel("Verify \(label)")
                            .accessibilityIdentifier(snapshots.identifier("verify", entry))
                        Button("Export…") { chooseDestination(for: entry, label: label) }
                            .help(HvfSavedSnapshotExport.scope)
                            .accessibilityLabel("Export \(label)")
                            .accessibilityIdentifier(snapshots.identifier("export", entry))
                        if let newVM {
                            Button("New VM…") { newVM(entry) }
                                .help("Create a separate VM from this disk and its boot settings. The original VM stays as it is.")
                                .accessibilityLabel("New VM from \(label)")
                                .accessibilityIdentifier(snapshots.identifier("new-vm", entry))
                        }
                        Button("Rename…") { newName = entry.name ?? ""; renaming = entry }
                            .accessibilityLabel("Rename \(label)")
                            .accessibilityIdentifier(snapshots.identifier("rename", entry))
                        Spacer()
                        Button("Restore…") { request(.restore, entry, label: label) }
                            .accessibilityLabel("Restore \(label)")
                            .accessibilityIdentifier(snapshots.identifier("restore", entry))
                            .disabled(suspended || session.hasActiveRuntimeWork)
                        // Deleting frees space while Windows runs (HvfWindowsSnapshotExecution.deleteSnapshot).
                        Button("Delete…", role: .destructive) { request(.delete, entry, label: label) }
                            .accessibilityLabel("Delete \(label)")
                            .accessibilityIdentifier(snapshots.identifier("delete", entry))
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
                snapshots.refresh(entries)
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
                if let bundle = HvfDiskGrow.bundle(config: config) {
                    model.rename(entry.url, to: newName, bundle: bundle, session: session)
                    announceResult(of: nil)
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(confirmation?.title ?? "", isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
        ), titleVisibility: .visible, presenting: confirmation) { confirmation in
            if confirmation.saveFirst != nil {
                Button("Save Current and Restore") { announceResult(of: model.confirm(confirmation, savingCurrent: true)) }
                    .accessibilityIdentifier("bridgevm.runtime.snapshot.saveAndRestore")
            }
            Button(confirmation.action, role: .destructive) { announceResult(of: model.confirm(confirmation)) }
                .accessibilityIdentifier("bridgevm.runtime.snapshot.confirm")
            Button("Cancel", role: .cancel) {}
        } message: { confirmation in
            Text(session.guestText(confirmation.message(hasDataDisks: !config.dataDisks.isEmpty)))
        }
    }

    /// Said by the card whose button started it, not by each open card, and not for a snapshot from the Virtual
    /// Machine menu, which the display's strip says. Without `work`, a refusal or a failed rename is already there.
    private func announceResult(of work: Task<Void, Never>?) {
        Task { [session] in
            await work?.value
            guard !session.snapshotModel.busy, let status = session.snapshotModel.status else { return }
            HvfNoticeAnnouncement.post(session.guestText(status))
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            TextField("Search snapshots", text: $snapshots.query, prompt: Text("Search snapshots by name or ID"))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("bridgevm.runtime.snapshot.search")
            if !snapshots.query.isEmpty {
                Button { snapshots.query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear snapshot search")
                .accessibilityIdentifier("bridgevm.runtime.snapshot.search.clear")
                .help("Clear snapshot search")
            }
        }
    }

    private func chooseDestination(for entry: HvfWindowsSnapshotStore.Entry, label: String) {
        let panel = NSOpenPanel()
        panel.prompt = "Export"
        panel.message = "Choose where to create a new folder for “\(label)”. \(HvfSavedSnapshotExport.scope)"
        if entry.live { panel.message += " " + HvfLiveSnapshot.diskCopyNotice }
        FileSelection.present(panel, directories: true) { [session, config] folder in
            announceResult(of: session.snapshotModel.export(entry, to: folder, session: session, configuration: config))
        }
    }

    private func request(_ operation: HvfWindowsSnapshotCommand.Operation, _ entry: HvfWindowsSnapshotStore.Entry, label: String) {
        let mismatch = entry.hardware.flatMap { $0.differs(from: config) ? $0 : nil }
        confirmation = model.confirmation(for: operation, snapshotDate: entry.date, label: label, live: entry.live,
                                          mismatch: mismatch, saveFirst: { [session, config] operation in
            try await session.runSnapshot(operation, configuration: config, target: entry.url, savingCurrent: true)
        }) { [session, config] operation in
            try await session.runSnapshot(operation, configuration: config, target: entry.url)
        }
    }
}
