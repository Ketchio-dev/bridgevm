import SwiftUI
import AppKit

struct LibraryDashboardRoute: View {
    @ObservedObject var library: LibraryModel

    var body: some View {
        if let detail = library.selectedDetail,
           !library.shouldShowWindowsInstall(for: detail.config) {
            let dashboard = LibraryDashboardDetail(config: detail.config, model: detail.model, library: library)
            if let session = library.hvfRuntimeDetailSession(for: detail.config) {
                LibraryDashboardObservedRuntime(session: session, detail: dashboard).id(detail.config.slug)
            } else {
                dashboard.id(detail.config.slug)
            }
        } else {
            LibraryDetailView(library: library)
        }
    }
}

struct LibraryDashboardDetail: View {
    @Environment(\.libraryWindowPresentation) private var presentation
    let config: VMConfig
    @ObservedObject var model: ControlModel
    @ObservedObject var library: LibraryModel
    var runtimeState: LibraryDashboardRuntimeState? = nil
    var ownedRunGraphics: HvfGraphics3DStatus?
    /// The failure the runtime controls already show in red under the buttons.
    var runtimeFailure: String? = nil
    @State private var showingAdvanced = false
    @State private var showingSettings = false
    @State private var initialSettingsSection: HvfVMSettingsSheet.Destination?
    @State private var announcedStatus: String?
    @Environment(\.controlActiveState) private var controlActiveState
    @State private var diskRefresh = 0
    @State private var diskReading: (request: DiskRequest, usage: LibraryDiskUsage?, dataDisks: LibraryDiskUsage.DataDisks?)?

    private var diskRequest: DiskRequest { DiskRequest(config: config, status: statusText, refresh: diskRefresh) }

    private struct DiskRequest: Equatable {
        let config: VMConfig
        let status: String
        let refresh: Int
    }

    var body: some View {
        Group {
            if showingAdvanced {
                advancedView
            } else {
                dashboard
            }
        }
        // VoiceOver hears when the VM settles in a new state; the state it opened in stays quiet.
        .onAppear { announcedStatus = Self.announcedStatuses.contains(statusText) ? statusText : nil }
        .onChange(of: statusText) { _, status in
            guard let message = Self.statusAnnouncement(name: config.name, status: status, after: announcedStatus) else { return }
            announcedStatus = status
            AccessibilityNotification.Announcement(message).post()
        }
        .focusedSceneValue(\.hvfVMSettings, settingsSession == nil || presentation?.wrappedValue.sheetOpen == true
            || presentation?.wrappedValue.previewingAnotherVM(config.slug) == true ? nil : { showingSettings = true })
        .sheet(isPresented: $showingSettings, onDismiss: { initialSettingsSection = nil }) { settingsSheet }
        .onChange(of: presentation?.wrappedValue.settingsRequest, initial: true) { _, request in
            guard let request, request.slug == config.slug else { return }
            initialSettingsSection = request.section
            presentation?.wrappedValue.settingsRequest = nil
            showingSettings = settingsSession != nil
        }
    }

    @ViewBuilder var settingsSheet: some View {
        if let session = settingsSession {
            HvfVMSettingsSheet(session: session, initialSection: initialSettingsSection).id(ObjectIdentifier(session))
        }
    }

    private var settingsSession: HvfEngineSession? {
        config.engineKind == .hvfEngine ? library.hvfRuntimeDetailSession(for: config) : nil
    }

    private var dashboard: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 16) {
                    hero
                    if let note = visibleStatusNote {
                        Text(note).font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                    if diskReading?.request == diskRequest, let warning = diskReading?.dataDisks?.warning {
                        Label(warning, systemImage: "exclamationmark.triangle")
                            .font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                    if let job = library.cloneJobs[config.slug], job.canCancel {
                        Button("Cancel Duplicate") { library.cancelDuplicate(job, of: config.slug) }
                            .accessibilityIdentifier("bridgevm.clone.cancel")
                    }
                    // A Quit waits for this VM's move, duplicate or delete; it can be called off here.
                    if library.fileOperationTitle(for: config.slug) != nil { VMPreparationQuitStatus(library: library) }
                    actionStrip
                    if let owner = settingsSession?.ownedController, owner.activeHelperGeneration != nil {
                        LibraryVMUsageDisclosure(owner: owner)
                    }
                }
                .padding(20).modifier(LibraryCardSurface())
                configurationCard
            }
            .padding(24)
            .frame(maxWidth: 760, alignment: .topLeading)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .background(LibraryAppearance.canvas)
        // The VM window has the VM's name: two windows of that name in the Window menu and Mission Control.
        .navigationTitle("Library")
        .navigationSubtitle(config.name)
    }

    private var hero: some View {
        HStack(alignment: .top, spacing: 20) {
            LibraryVMScreen(config: config, root: library.rootURL)
            VStack(alignment: .leading, spacing: 8) {
                Text(config.name).font(.system(size: 27, weight: .bold)).lineLimit(2)
                if let id = library.disambiguatingID(for: config) {
                    Text("VM ID: \(id)").font(.caption.monospaced()).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 7) {
                    LibraryVMRunState(text: statusText, color: statusColor,
                        session: library.hvfRuntimeSessions.existingRecord(slug: config.slug)?.session, dot: 8)
                }
                .font(.headline)
                if config.displayName != config.name {
                    Text(config.displayName).foregroundStyle(.secondary).lineLimit(2)
                }
                // Only what differs from a standard VM: another engine, or graphics other than the standard display.
                if let detail = heroDetail {
                    Text(detail).font(.callout).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var actionStrip: some View {
        if config.engineKind == .hvfEngine {
            if let session = settingsSession {
                LibraryDashboardRuntimeControls(config: config, model: model,
                    library: library, session: session,
                    showAdvanced: { showingAdvanced = true }, showSettings: { showingSettings = true })
            } else {
                LibraryDashboardUnavailableRuntimeControls(config: config, model: model,
                    library: library, showAdvanced: { showingAdvanced = true })
            }
        } else {
            Label(BackendKind.unsupportedNotice, systemImage: "exclamationmark.triangle")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("bridgevm.dashboard.unsupported-engine")
        }
    }

    private var configurationCard: some View {
        let request = diskRequest
        let reading = diskReading?.request == request ? diskReading : nil
        let placeholder = reading == nil ? "Loading…" : "Unavailable"
        let capacity = reading?.usage.map { LibraryDiskUsage.sizeText($0.capacity) } ?? placeholder
        let allocated = reading?.usage.map { LibraryDiskUsage.sizeText($0.allocated) } ?? placeholder
        return VStack(alignment: .leading, spacing: 16) {
            Text("Configuration").font(.headline)
            // Top-aligned, so a value that wraps (Shared network (NAT)) keeps its row's titles level.
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .topLeading), count: 2),
                      alignment: .leading, spacing: 18) {
                LibraryMetadataLabel(title: "CPUs", value: "\(config.hvfCPUs)", symbol: "cpu")
                LibraryMetadataLabel(title: "Memory", value: VMResourceLimits.memoryText(mib: config.hvfRAMMiB),
                                     symbol: "memorychip")
                LibraryMetadataLabel(title: "Display", value: Self.displayText(for: config), symbol: "display")
                if config.engineKind == .hvfEngine {
                    LibraryMetadataLabel(title: "Network", value: config.networkEnabled == false ? "Off" : "Shared network (NAT)",
                                         symbol: "network")
                    LibraryMetadataLabel(title: "System disk size", value: capacity, symbol: "internaldrive")
                        .accessibilityLabel("System disk size").accessibilityValue(capacity)
                    LibraryMetadataLabel(title: "Allocated on Mac", value: allocated, symbol: "externaldrive")
                        .accessibilityLabel("System disk space allocated on Mac").accessibilityValue(allocated)
                        .help("Space allocated to the system disk file. APFS can share blocks with snapshots and copies.")
                }
            }
            if let dataDisks = reading?.dataDisks {
                Label(dataDisks.summary, systemImage: "externaldrive").font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack(spacing: 12) {
                Image(systemName: "folder").foregroundStyle(.secondary).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Location").font(.caption).foregroundStyle(.secondary)
                    Text(verbatim: (config.bundlePath as NSString).abbreviatingWithTildeInPath)
                        .font(.callout).lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled).help(config.bundlePath)
                }
                // Combined, selectable text left VoiceOver only the title.
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Location").accessibilityValue(config.bundlePath)
                Spacer(minLength: 0)
                Button("Show in Finder") {
                    library.revealBundleInFinder(config) { NSWorkspace.shared.activateFileViewerSelecting($0) }
                }
                .fixedSize()
            }
        }
        .padding(20).modifier(LibraryCardSurface())
        // Refresh Library republishes the list even when only the disk changed, not its registration.
        .onReceive(library.$vms.dropFirst()) { _ in diskRefresh += 1 }
        .onDisappear { diskReading = nil }
        .onChange(of: controlActiveState) { _, state in
            if state == .key { diskRefresh += 1 }
        }
        .task(id: request) {
            guard request.config.engineKind == .hvfEngine else { return }
            let result = await Task.detached(priority: .utility) {
                (request, LibraryDiskUsage.read(request.config), LibraryDiskUsage.readDataDisks(request.config))
            }.value
            if !Task.isCancelled { diskReading = result }
        }
    }

    @ViewBuilder private var advancedView: some View {
        VStack(spacing: 0) {
            HStack {
                Button { showingAdvanced = false } label: {
                    Label("Dashboard", systemImage: "chevron.left")
                }
                .accessibilityIdentifier("bridgevm.dashboard.back")
                Spacer()
                Text("Advanced Controls").font(.headline)
                Spacer()
                Color.clear.frame(width: 80, height: 1)
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            Divider()
            LibraryRuntimeDetailContent(config: config, library: library)
        }
    }

    private var heroDetail: String? {
        let parts = [config.engineKind == .hvfEngine ? (config.isLinux ? HvfLinuxGuest.label : nil) : config.engineDetailLabel, graphicsLabel].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var graphicsLabel: String? {
        guard config.engineKind == .hvfEngine else { return nil }
        return HvfGraphicsRuntimePresentation.classify(running: model.running,
            ownedRun: ownedRunGraphics, saved3D: config.experimental3DAllowed).label
    }

    var statusText: String {
        if config.installPending == true { return "Installation required" }
        if let operation = library.fileOperationTitle(for: config.slug) { return operation }
        return runtimeState?.title ?? (model.running ? "Running" : "Stopped")
    }

    /// Passing states (starting, booting, shutting down, working) are not announced.
    static let announcedStatuses: Set<String> = ["Running", "Paused", "Stopped", "Needs attention"]

    static func statusAnnouncement(name: String, status: String, after previous: String?) -> String? {
        announcedStatuses.contains(status) && status != previous ? "\(name): \(status)" : nil
    }

    var visibleStatusNote: String? {
        if let runtimeState {
            let note = runtimeState.note(model.statusNote)
            return note == runtimeFailure ? nil : note
        }
        return model.statusNote.isEmpty ? nil : model.statusNote
    }

    private var statusColor: Color {
        if config.installPending == true { return .orange }
        if library.fileOperationTitle(for: config.slug) != nil { return .blue }
        return runtimeState?.color ?? (model.running ? .green : .secondary)
    }

    static func displayText(for config: VMConfig) -> String {
        guard config.engineKind == .hvfEngine else {
            return "\(config.displayWidth) × \(config.displayHeight)"
        }
        if config.isLinux { return "Fit to window" }
        if HvfEngineConfig.virtioGpu2d(for: config) {
            guard let retina = config.retinaResolution else { return "Fit to window" }
            return retina ? "Retina · Fit to window" : "100% scaling · Fit to window"
        }
        if let mode = HvfGuestResolutionPicker.firmwareMode(config.guestResolution) {
            return mode.replacingOccurrences(of: "x", with: " × ") + " at startup"
        }
        // Automatic preserves an existing firmware choice. A supplied invalid mode leaves it untouched.
        return config.guestResolution == nil ? "Automatic" : "Firmware setting at startup"
    }
}

struct LibraryDashboardUnavailableRuntimeControls: View {
    let config: VMConfig
    @ObservedObject var model: ControlModel
    @ObservedObject var library: LibraryModel
    let showAdvanced: () -> Void

    var body: some View {
        LibraryDashboardActionBar(library: library, config: config, runtimeActive: model.running, lifecycleBusy: false,
            open: { LibraryDashboardPrimaryAction.perform(config: config, model: model, library: library) },
            showAdvanced: showAdvanced, runtime: {
            if model.running {
                Button("Shut Down", systemImage: "stop.fill") {
                    LibraryDashboardPrimaryAction.stop(config: config, model: model, library: library)
                }
                .help("Shut Down")
            }
        })
    }
}
