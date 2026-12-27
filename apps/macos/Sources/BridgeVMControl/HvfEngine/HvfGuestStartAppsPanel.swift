#if canImport(AppKit)
import SwiftUI

/// Virtual Machine > Windows Apps > All Apps…
@MainActor
struct HvfGuestStartAppsPanel: View {
    @ObservedObject var apps: HvfGuestStartAppsController
    let open: @MainActor (HvfGuestStartApp) -> Void
    @State private var search = ""
    @State private var selection: HvfGuestStartApp?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.hvfCloseSheet) private var closeSheet

    private func close() { if let closeSheet { closeSheet() } else { dismiss() } }

    private var matches: [HvfGuestStartApp] {
        search.isEmpty ? apps.apps : apps.apps.filter { $0.name.localizedStandardContains(search) }
    }

    private func move(down: Bool) {
        let shown = matches
        guard !shown.isEmpty else { return }
        let index = selection.flatMap { shown.firstIndex(of: $0) }
        let next = down ? min((index ?? -1) + 1, shown.count - 1) : max((index ?? shown.count) - 1, 0)
        selection = shown[next]
        HvfNoticeAnnouncement.post(shown[next].name)
    }

    private func choice(in shown: [HvfGuestStartApp]) -> HvfGuestStartApp? {
        if let selection { return shown.contains(selection) ? selection : nil }
        return !search.isEmpty && shown.count == 1 ? shown.first : nil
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
                if value != search { selection = nil; search = value }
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
                    Button { launch(app) } label: {
                        HStack {
                            Text(app.name)
                            Spacer()
                            if app == choice { Image(systemName: "return").accessibilityLabel("Press Return to open") }
                        }.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(app == selection ? .isSelected : [])
                    .listRowBackground(app == selection ? Color.accentColor.opacity(0.16) : Color.clear)
                }
                .onChange(of: selection) { _, app in
                    if let app { reader.scrollTo(app.id, anchor: .center) }
                }
            }
        }
        .padding().frame(minWidth: 380, minHeight: 420)
        .onAppear { if apps.unavailableReason == nil { apps.loadIfStale() } }
    }
}
#endif
