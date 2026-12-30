import SwiftUI

extension LibraryModel {
    var vmNameCounts: [String: Int] {
        vms.reduce(into: [:]) { $0[$1.name, default: 0] += 1 }
    }

    func disambiguatingID(for config: VMConfig) -> String? {
        vmNameCounts[config.name, default: 0] > 1 ? config.slug : nil
    }
}

struct LibraryWorkspaceList: View {
    @Environment(\.libraryWindowPresentation) private var presentation
    @ObservedObject var library: LibraryModel
    @Binding var query: String
    var focusesSearchOnAppear = false
    var didSelect: (() -> Void)?
    // Committing a selection opens the dashboard and dismisses the compact list. Arrows only preview.
    @State private var standalonePreview: String?
    private var searchID: String? {
        get { presentation.map { $0.wrappedValue.searchPreviewID } ?? standalonePreview }
        nonmutating set {
            if let presentation { presentation.wrappedValue.searchPreviewID = newValue }
            else { standalonePreview = newValue }
        }
    }

    func matchingVMs(pinned: Set<String>) -> [VMConfig] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = term.isEmpty ? library.vms : library.vms.filter {
            $0.name.localizedStandardContains(term)
                || $0.displayName.localizedStandardContains(term)
                || $0.slug.localizedStandardContains(term)
                || ($0.engineKind == .hvfEngine && ($0.isLinux ? "Linux" : "Windows").localizedStandardContains(term))
        }
        guard !pinned.isEmpty else { return matches }
        return matches.filter { pinned.contains($0.slug) } + matches.filter { !pinned.contains($0.slug) }
    }

    private func navigate(_ action: LibrarySearchTextField.Action) {
        if action == .endEditing {
            searchID = nil
            return
        }
        // A command can arrive before SwiftUI redraws after an edit or a pin change.
        let matches = matchingVMs(pinned: library.pinnedSlugs)
        guard !matches.isEmpty else { return }
        if action == .submit {
            // A single match needs no arrow press. Don't guess between matches.
            let slug = searchID ?? (matches.count == 1 ? matches.first?.slug : nil)
            guard let slug, matches.contains(where: { $0.slug == slug }) else { return }
            searchID = nil
            library.selectedID = slug
            didSelect?()
            return
        }
        let current = matches.firstIndex { $0.slug == searchID }
        let next = action == .down ? min((current ?? -1) + 1, matches.count - 1)
                                   : max((current ?? matches.count) - 1, 0)
        let config = matches[next]
        searchID = config.slug
        let id = library.disambiguatingID(for: config)
        HvfNoticeAnnouncement.post(id.map { "\(config.name), VM ID \($0)" } ?? config.name)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if library.vms.isEmpty {
                emptyState
            } else {
                LibrarySearchField(query: Binding(get: { query }, set: { searchID = nil; query = $0 }),
                                   focusesOnAppear: focusesSearchOnAppear, navigate: navigate)
                    .padding(.horizontal, 22).padding(.vertical, 16)
                let pinned = library.pinnedSlugs
                let results = matchingVMs(pinned: pinned)
                let nameCounts = library.vmNameCounts
                ScrollViewReader { reader in
                    let previewIndex = searchID.flatMap { id in results.firstIndex { $0.slug == id } }
                    ScrollView {
                        LazyVStack(spacing: 12) {
                            ForEach(results, id: \.slug) { config in
                                LibraryWorkspaceRow(
                                    library: library,
                                    config: config,
                                    model: library.model(for: config),
                                    selected: library.selectedID == config.slug,
                                    previewed: searchID == config.slug,
                                    didSelect: { searchID = nil; didSelect?() },
                                    registrationID: nameCounts[config.name, default: 0] > 1 ? config.slug : nil,
                                    pinned: pinned.contains(config.slug)
                                )
                            }
                        }
                        .padding(.horizontal, 22).padding(.bottom, 22)
                    }
                    .onChange(of: previewIndex) { _, index in
                        if let index { reader.scrollTo(results[index].slug) }
                        else { searchID = nil }
                    }
                }
                .overlay {
                    if results.isEmpty {
                        ContentUnavailableView {
                            Label("No results", systemImage: "magnifyingglass")
                        } description: {
                            Text("Try a VM name, ID, or guest OS.")
                        }
                        .accessibilityIdentifier("bridgevm.library.search.no-results")
                    }
                }
            }
        }
        .background(LibraryAppearance.canvas)
        .navigationTitle("Virtual machines")
        .onDisappear { searchID = nil }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            // At the overview column's minimum width New VM keeps only its icon, so the title fits.
            ViewThatFits(in: .horizontal) {
                headerRow(compact: false)
                headerRow(compact: true)
            }
            let progress = library.firstRunImport
            if progress.isBusy || progress.error != nil || progress.cancelledDraft != nil || progress.publishedConfig != nil {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Button("Show Import Status", action: showImportStatus)
                        .accessibilityIdentifier("bridgevm.library.overview.import-status")
                        .fixedSize()
                    if progress.isBusy, let stage = progress.stage,
                       didSelect != nil || library.selectedID != LibraryModel.firstRunImportSelectionID {
                        Text(stage.label).font(.caption).monospacedDigit()
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if !library.libraryIssues.isEmpty {
                LibraryIssuesSection(issues: library.libraryIssues)
            }
        }
        .padding(22)
    }

    func showImportStatus() {
        library.selectedID = LibraryModel.firstRunImportSelectionID
        didSelect?()
    }

    private func headerRow(compact: Bool) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Virtual machines").font(.system(size: 28, weight: .bold))
                    .lineLimit(1).minimumScaleFactor(compact ? 0.8 : 1)
                Text(library.vms.count == 1 ? "1 VM" : "\(library.vms.count) VMs")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            let newVM = Button { presentation?.wrappedValue.newVM() } label: {
                Label("New VM", systemImage: "plus")
            }
            .help("New VM")
            .buttonStyle(.borderedProminent).controlSize(.large)
            .accessibilityIdentifier("bridgevm.library.overview.create")
            if compact { newVM.labelStyle(.iconOnly) } else { newVM }
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No virtual machines yet", systemImage: "desktopcomputer")
        } description: {
            Text("Create a VM or import an existing one.")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct LibraryWorkspaceRow: View {
    @ObservedObject var library: LibraryModel
    let config: VMConfig
    @ObservedObject var model: ControlModel
    let selected: Bool
    var previewed = false
    var didSelect: (() -> Void)?
    var runtimeState: LibraryDashboardRuntimeState? = nil
    var registrationID: String? = nil
    var pinned = false

    private var accessibleName: String {
        registrationID.map { "\(config.name), VM ID \($0)" } ?? config.name
    }

    var body: some View {
        HStack(spacing: 8) {
            if let session = library.hvfRuntimeSessions.existingSession(for: config) {
                LibraryObservedWorkspaceRow(session: session, row: self)
            } else { selectionButton }
            LibraryVMActionsMenu(library: library, config: config, size: CGSize(width: 30, height: 30),
                                 accessibleName: accessibleName, running: model.running)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(selected ? Color.blue.opacity(0.08) : LibraryAppearance.surface,
                    in: RoundedRectangle(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(selected || previewed ? Color.blue : Color.primary.opacity(0.09),
                              style: StrokeStyle(lineWidth: selected || previewed ? 2 : 1, dash: previewed && !selected ? [5, 4] : []))
                .allowsHitTesting(false)
        }
        .contextMenu { LibraryVMContextMenu(library: library, config: config, running: model.running) }
    }

    fileprivate var selectionButton: some View {
        let status = self.status
        return Button(action: select) {
            HStack(spacing: 16) {
                LibraryVMScreen(config: config, root: library.rootURL)
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 5) {
                        if previewed && !selected {
                            Image(systemName: "return").foregroundStyle(.blue).accessibilityHidden(true)
                        }
                        Text(config.name).font(.title3.weight(.semibold)).lineLimit(1)
                        if pinned {
                            Image(systemName: "pin.fill").font(.caption).foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                    }
                    if let registrationID {
                        Text("VM ID: \(registrationID)")
                            .font(.caption.monospaced()).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                            .help(registrationID)
                    }
                    HStack(spacing: 7) {
                        LibraryVMRunState(text: status.text, color: status.color,
                            session: library.hvfRuntimeSessions.existingRecord(slug: config.slug)?.session, dot: 8)
                    }
                    .font(.callout.weight(.medium))
                    Text(resourceText)
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(accessibleName)\(pinned ? ", Pinned" : ""), \(status.text), \(resourceText)")
        .accessibilityHint(previewed && !selected ? "Press Return to show VM details" : "Show VM details")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func select() {
        library.selectedID = config.slug
        didSelect?()
    }

    var status: (text: String, color: Color) {
        if let entry = library.windowsInstallSessions.record(for: config.slug),
           entry.session.isRunning || (config.installPending == true && entry.sourceConfig == config) {
            switch entry.session.stage {
            case .idle: break
            case .failed: return ("Installation failed", .red)
            case .cancelled: return ("Installation canceled", .secondary)
            case .done: return ("Installation complete", .green)
            default: return (entry.session.stage.label, .blue)
            }
        }
        if config.installPending == true { return ("Installation required", .orange) }
        if let operation = library.fileOperationTitle(for: config.slug) { return (operation, .blue) }
        if let runtimeState { return (runtimeState.title, runtimeState.color) }
        if model.running { return ("Running", .green) }
        return (HvfSuspend.isSuspended(bundlePath: config.bundlePath) ? "Suspended" : "Stopped", .secondary)
    }

    private var resourceText: String { Self.resourceText(config) }

    nonisolated static func resourceText(_ config: VMConfig) -> String {
        // What a start uses, also when vm.json leaves them out, as Settings and the dashboard show it.
        let cpu = VMResourceLimits.cpuText(config.hvfCPUs)
        let memory = "\(VMResourceLimits.memoryText(mib: config.hvfRAMMiB)) memory"
        // Only one engine ships, so the row names it only when the VM can't use it.
        return "\(cpu) · \(memory)" + (config.engineKind == .hvfEngine ? "" : " · \(config.engineDetailLabel)")
    }
}

/// The row label and its accessibility summary follow the same session as the detail.
private struct LibraryObservedWorkspaceRow: View {
    @ObservedObject var session: HvfEngineSession
    let row: LibraryWorkspaceRow

    var body: some View {
        var presentation = row
        presentation.runtimeState = LibraryDashboardRuntimeState(session: session, observedRunning: row.model.running)
        return presentation.selectionButton
    }
}

struct LibrarySearchField: View {
    @Binding var query: String
    var focusesOnAppear = false
    var navigate: ((LibrarySearchTextField.Action) -> Void)?
    @State private var focusRequests = 0

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            LibrarySearchTextField(query: $query, focusRequests: focusRequests, navigate: navigate)
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .accessibilityLabel("Clear search")
                .accessibilityIdentifier("bridgevm.library.search.clear")
            }
        }
        .onAppear {
            if focusesOnAppear {
                DispatchQueue.main.async { focusRequests += 1 }
            }
        }
        .frame(minHeight: 32)
        .padding(12)
        .background(LibraryAppearance.inset, in: RoundedRectangle(cornerRadius: 10))
        .background {
            Button("Search VMs") { focusRequests += 1 }
                .keyboardShortcut("f", modifiers: .command)
                .focusable(false)
                .accessibilityHidden(true)
                .opacity(0)
        }
    }
}
