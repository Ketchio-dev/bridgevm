#if canImport(AppKit)
import SwiftUI

/// Virtual Machine > Windows Apps > All Apps…
@MainActor
struct HvfGuestStartAppsPanel: View {
    @ObservedObject var apps: HvfGuestStartAppsController
    let open: @MainActor (HvfGuestStartApp) -> Void
    @State private var search = ""
    // Losing an explicit choice on refresh must not make Return open a different, now unique match.
    private enum Selection: Equatable { case search, app(HvfGuestStartApp), removed }
    @State private var selection = Selection.search
    @Environment(\.dismiss) private var dismiss
    @Environment(\.hvfCloseSheet) private var closeSheet

    private func close() { if let closeSheet { closeSheet() } else { dismiss() } }

    private func matchesSearch(_ app: HvfGuestStartApp) -> Bool {
        search.isEmpty || app.name.localizedStandardContains(search)
    }

    private var matches: [HvfGuestStartApp] {
        search.isEmpty ? apps.apps : apps.apps.filter(matchesSearch)
    }

    private func move(down: Bool) {
        let shown = matches
        guard !shown.isEmpty else { return }
        let index = shown.firstIndex { selection == .app($0) }
        let next = down ? min((index ?? -1) + 1, shown.count - 1) : max((index ?? shown.count) - 1, 0)
        selection = .app(shown[next])
        HvfNoticeAnnouncement.post(shown[next].name)
    }

    private func choice(in shown: [HvfGuestStartApp]) -> HvfGuestStartApp? {
        switch selection {
        case .search: return !search.isEmpty && shown.count == 1 ? shown.first : nil
        case let .app(app): return shown.contains(app) ? app : nil
        case .removed: return nil
        }
    }

    private func launch(_ app: HvfGuestStartApp) {
        guard apps.unavailableReason == nil, apps.apps.contains(app) else { return }
        open(app)
        close()
    }

    var body: some View {
        let shown = matches
        let choice = choice(in: shown)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Windows Apps").font(.headline)
                Spacer()
                Button("Refresh") { apps.refresh() }.disabled(apps.status == .loading || apps.unavailableReason != nil)
                Button("Close") { close() }.keyboardShortcut(.cancelAction)
            }
            PaletteSearchField(text: Binding(get: { search }, set: { value in
                if value != search { selection = .search; search = value }
            }), focusRequest: 0, move: move, submit: {
                if let app = self.choice(in: matches) { launch(app) }
            }, prompt: "Search apps", identifier: "runtime.windowsApps.search")
            .padding(7).background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
            if let reason = apps.unavailableReason ?? (apps.apps.isEmpty ? apps.statusText : nil) {
                Text(reason).foregroundStyle(.secondary).accessibilityIdentifier("runtime.windowsApps.status")
            } else if shown.isEmpty {
                Text("No matching apps. Try another name.").foregroundStyle(.secondary)
            }
            ScrollViewReader { reader in
                List(shown) { app in
                    HStack(spacing: 10) {
                        Button { launch(app) } label: {
                            HStack {
                                Text(app.name)
                                Spacer()
                                if app == choice { Image(systemName: "return").accessibilityLabel("Press Return to open") }
                            }.contentShape(Rectangle())
                        }
                        .accessibilityAddTraits(selection == .app(app) ? .isSelected : [])
                        if apps.canPin {
                            let pinned = apps.isPinned(app)
                            Button { apps.togglePin(app) } label: {
                                Image(systemName: pinned ? "pin.fill" : "pin")
                                    .foregroundStyle(pinned ? Color.accentColor : Color.secondary)
                                    .frame(width: 24, height: 24).contentShape(Rectangle())
                            }
                            .accessibilityLabel(pinned ? "Unpin \(app.name)" : "Pin \(app.name) to the top of the menus")
                            .help(pinned ? "Unpin from Windows Apps and the Dock menu" : "Pin to the top of Windows Apps and the Dock menu")
                            .keyboardShortcut(app == choice ? KeyboardShortcut("p", modifiers: .command) : nil)
                        }
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(selection == .app(app) ? Color.accentColor.opacity(0.16) : Color.clear)
                }
                .onChange(of: selection) { _, choice in
                    if case let .app(app) = choice { reader.scrollTo(app.id, anchor: .center) }
                }
            }
        }
        .padding().frame(minWidth: 380, minHeight: 420)
        .onAppear { if apps.unavailableReason == nil { apps.loadIfStale() } }
        // Observe every list, including the empty one published at reboot even if the next list is identical.
        .onReceive(apps.$apps) { list in
            guard case let .app(app) = selection else { return }
            let id = app.appID.lowercased()
            let current = list.first { $0.appID.lowercased() == id && matchesSearch($0) }
            selection = current.map(Selection.app) ?? .removed
        }
    }
}
#endif
