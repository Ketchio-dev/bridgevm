import SwiftUI

struct PaletteCommand: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let systemImage: String
    var announceSubtitle = false
    let action: () -> Void
}

/// ⌘K command palette — invoke any VM action by name (Pro power surface).
struct CommandPaletteView: View {
    @ObservedObject var library: LibraryModel
    let createAction: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var selectedID: String?
    @State private var focusRequest = 0
    private let showDashboard: () -> Void
    private let openSettings: ((VMConfig, HvfVMSettingsSheet.Destination) -> Void)?

    init(library: LibraryModel, showDashboard: @escaping () -> Void = {},
         openSettings: ((VMConfig, HvfVMSettingsSheet.Destination) -> Void)? = nil, createAction: @escaping () -> Void) {
        self.library = library
        self.showDashboard = showDashboard
        self.openSettings = openSettings
        self.createAction = createAction
    }

    func commands(dismiss: @escaping () -> Void, reveal: @escaping ([URL]) -> Void,
                  search: String = "") -> [PaletteCommand] {
        // The selected VM's commands (Start, Open Display, Shut Down) leave a compact library list too, as Go to does.
        var c = library.selectedPaletteCommands { showDashboard(); dismiss() }
        c.append(.init(id: "create", title: "New VM", subtitle: "Install Windows, import a disk or try Linux", systemImage: "plus", action: createAction))
        c.append(.init(id: "reload-library", title: "Refresh Library", subtitle: "Read saved VMs from disk again",
                       systemImage: "arrow.clockwise") {
            library.reload()
            dismiss()
        })
        let pins = library.pinnedSlugs
        let counts = library.vmNameCounts
        func suffix(_ vm: VMConfig) -> String { counts[vm.name] == 1 ? "" : " · \(vm.slug)" }
        // Only the palette needs these here: the Virtual Machine menu already has the row actions.
        if let vm = library.vms.first(where: { $0.slug == library.selectedID }) {
            let target = vm.name + suffix(vm)
            let pinned = pins.contains(vm.slug)
            let stillSelected = { library.selectedID == vm.slug && library.vms.contains(vm) }
            c += appCommands(vm, target: target, dismiss: dismiss)
            c.append(.init(id: pinned ? "unpin.\(vm.slug)" : "pin.\(vm.slug)", title: pinned ? "Unpin" : "Pin to Top",
                           subtitle: target, systemImage: pinned ? "pin.slash" : "pin") {
                guard stillSelected(), library.pinnedSlugs.contains(vm.slug) == pinned else { return }
                library.setPinned(!pinned, for: vm)
                dismiss()
            })
            c.append(.init(id: "finder.\(vm.slug)", title: "Show in Finder", subtitle: target, systemImage: "folder") {
                guard stillSelected() else { return }
                dismiss()
                library.revealBundleInFinder(vm, reveal: reveal)
            })
            if let openSettings, library.hasHvfRuntimeDetail(vm), !library.shouldShowWindowsInstall(for: vm) {
                for section in HvfVMSettingsSheet.Destination.allCases {
                    c.append(.init(id: "settings.\(section.rawValue).\(vm.slug)", title: "Settings › \(section.title)",
                                   subtitle: target, systemImage: "gearshape") {
                        guard stillSelected(), library.hasHvfRuntimeDetail(vm), !library.shouldShowWindowsInstall(for: vm) else { return }
                        openSettings(vm, section)
                        dismiss()
                    })
                }
            }
        }
        let workspace = LibraryWorkspaceList(library: library, query: .constant(""))
        for vm in workspace.matchingVMs(pinned: pins) {
            if !search.isEmpty, vm.slug != library.selectedID {
                c += appCommands(vm, target: vm.name + suffix(vm), matching: search, dismiss: dismiss)
            }
            c.append(.init(id: "navigate.\(vm.slug)", title: "Go to \(vm.name)", subtitle: "Select this VM" + suffix(vm), systemImage: "desktopcomputer") {
                guard library.vms.contains(vm) else { return }
                library.selectedID = vm.slug
                showDashboard()
                dismiss()
            })
        }
        return c
    }

    /// Show the selected VM's pins up front. Search the others by app name without starting any VMs.
    private func appCommands(_ vm: VMConfig, target: String, matching: String = "",
                             dismiss: @escaping () -> Void) -> [PaletteCommand] {
        let apps = library.savedWindowsApps(for: vm).filter {
            matching.isEmpty || "Open \($0.name)".localizedStandardContains(matching)
        }
        guard !apps.isEmpty, let primary = library.primaryRuntimeAction(for: vm) else { return [] }
        let selection = library.selectedID
        let running = primary == "Open Display"
        let session = running ? library.hvfRuntimeSessions.existingSession(for: vm) : nil
        let boot = session?.guestBoot
        if running, HvfGuestStartApps.unavailableReason(session) != nil { return [] }
        let verb = running ? "In" : primary
        return apps.map { app in
            PaletteCommand(id: "app.\(verb).\(vm.slug).\(app.id)", title: "Open \(app.name)",
                           subtitle: "\(verb) \(target)", systemImage: "app", announceSubtitle: true) { [weak session] in
                guard !ControlDisplayClose.quitting, library.selectedID == selection, library.vms.contains(vm),
                      library.primaryRuntimeAction(for: vm) == primary,
                      library.savedWindowsApps(for: vm).contains(app) else { return }
                if running {
                    guard let session, library.hvfRuntimeSessions.owns(session, for: vm), session.guestBoot == boot,
                          session.catchUpForAppLaunch(), HvfGuestStartApps.unavailableReason(session) == nil else { return }
                    dismiss()
                    // Presenting the desktop would end App Windows.
                    let display = session.appWindows != nil
                        ? HvfDisplayWindowController.openStates.first { $0.session === session }
                        : HvfDisplayWindowController.present(session: session, title: session.displayTitle)
                    display?.startApps.openAfterStart(app)
                } else {
                    dismiss()
                    Task { if library.selectedID == selection { await library.openPinnedApp(app, in: vm) } }
                }
            }
        }
    }

    private var filtered: [PaletteCommand] {
        let commands = commands(dismiss: { dismiss() }, reveal: { NSWorkspace.shared.activateFileViewerSelecting($0) },
                                search: query)
        return query.isEmpty ? commands
            // Case and accents ignored, as the library search does: “cafe” finds Go to Café.
            : commands.filter { $0.title.localizedStandardContains(query) || $0.subtitle.localizedStandardContains(query) }
    }

    private func choice(in matches: [PaletteCommand]) -> PaletteCommand? {
        if let selectedID { return matches.first { $0.id == selectedID } }
        return !query.isEmpty && matches.count == 1 ? matches.first : nil
    }

    private func setQuery(_ value: String) {
        if value != query { selectedID = nil; query = value }
    }

    private func move(down: Bool) {
        let matches = filtered
        guard !matches.isEmpty else { return }
        let current = matches.firstIndex { $0.id == selectedID }
        let last = matches.count - 1
        let next = down ? min((current ?? -1) + 1, last) : max((current ?? matches.count) - 1, 0)
        let command = matches[next]
        selectedID = command.id
        // Focus stays in the search field. Read the VM as well for cross-VM actions.
        HvfNoticeAnnouncement.post(command.announceSubtitle ? "\(command.title), \(command.subtitle)" : command.title)
    }

    var body: some View {
        let matches = filtered
        let returnCommand = choice(in: matches)
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                PaletteSearchField(text: Binding(get: { query }, set: setQuery), focusRequest: focusRequest,
                                   move: move, submit: { choice(in: filtered)?.action() })
                if !query.isEmpty {
                    Button {
                        setQuery("")
                        focusRequest += 1
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(14)
            Divider()
            PaletteResults(matches: matches, selectedID: selectedID, returnID: returnCommand?.id)
        }
        .frame(width: 480, height: 400)
    }
}

private struct PaletteResults: View {
    let matches: [PaletteCommand]
    let selectedID: String?
    let returnID: String?

    var body: some View {
        ScrollViewReader { reader in
            List(matches) { cmd in
                Button(action: cmd.action) {
                    HStack(spacing: 10) {
                        Image(systemName: cmd.systemImage).frame(width: 22).foregroundStyle(.tint)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(cmd.title)
                            Text(cmd.subtitle).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if cmd.id == returnID {
                            Image(systemName: "return").foregroundStyle(.secondary)
                                .accessibilityLabel("Press Return to run")
                        }
                    }
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(cmd.id == selectedID ? .isSelected : [])
                .listRowBackground(cmd.id == selectedID ? Color.accentColor.opacity(0.16) : Color.clear)
            }
            .onChange(of: selectedID) { _, id in
                if let id { reader.scrollTo(id, anchor: .center) }
            }
        }
        .overlay {
            if matches.isEmpty {
                ContentUnavailableView("No matching commands", systemImage: "magnifyingglass",
                    description: Text("Try another command or VM name."))
            }
        }
    }
}
