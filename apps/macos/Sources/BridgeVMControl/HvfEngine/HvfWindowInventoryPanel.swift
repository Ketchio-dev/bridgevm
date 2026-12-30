#if canImport(AppKit)
import SwiftUI
import BridgeVMWindowProtocol

/// Virtual Machine > Show Open Windows, also presented as a separate window in App Windows.
@MainActor
struct HvfWindowInventoryPanel: View {
    @StateObject private var model: HvfWindowInventoryController
    @State private var search = ""
    @State private var selection: String?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.hvfCloseSheet) private var closeSheet

    init(session: HvfEngineSession) {
        _model = StateObject(wrappedValue: HvfWindowInventoryController(session: session))
    }

    init(model: HvfWindowInventoryController) {
        _model = StateObject(wrappedValue: model)
    }

    private func close() { if let closeSheet { closeSheet() } else { dismiss() } }

    private var matches: [GuestWindowRecord] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return model.records }
        return model.records.filter { $0.title.localizedStandardContains(query) || $0.exe?.localizedStandardContains(query) == true }
    }

    private func move(down: Bool) {
        let shown = matches
        guard !shown.isEmpty, !model.isLoading else { return }
        let index = shown.firstIndex { $0.windowTarget == selection }
        let next = down ? min((index ?? -1) + 1, shown.count - 1) : max((index ?? shown.count) - 1, 0)
        selection = shown[next].windowTarget
        HvfNoticeAnnouncement.post("\(shown[next].title), \(detail(shown[next]))")
    }

    private func choice(in shown: [GuestWindowRecord]) -> GuestWindowRecord? {
        if let selection { return shown.first { $0.windowTarget == selection } }
        return shown.count == 1 && !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? shown.first : nil
    }

    private func submit() {
        guard let record = choice(in: matches) else { return }
        if model.bringToFront(record) { selection = nil }
    }

    private func detail(_ record: GuestWindowRecord) -> String {
        var parts = [String]()
        if let exe = record.exe { parts.append(exe) }
        if record.isMinimized {
            parts.append("Minimized") // Windows reports placeholder bounds while minimized.
        } else {
            if record.isForeground { parts.append("In front") }
            if record.isPopup { parts.append("Pop-up") }
            parts.append("\(record.width) × \(record.height)")
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        let shown = matches
        let selected = choice(in: shown)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Open Windows").font(.headline)
                Spacer()
                Button("Refresh") { selection = nil; model.refresh() }
                    .disabled(model.isLoading).keyboardShortcut("r")
                Button("Close") { close() }.keyboardShortcut(.cancelAction)
            }
            PaletteSearchField(text: Binding(get: { search }, set: { value in
                if value != search { selection = nil; search = value }
            }), focusRequest: 0, move: move, submit: submit,
                prompt: "Search by title or application", identifier: "runtime.windows.search")
                .padding(7).background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
            ScrollViewReader { reader in
                List(shown, id: \.windowTarget, selection: $selection) { record in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(record.title).lineLimit(1).truncationMode(.middle)
                        Text(detail(record)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .tag(record.windowTarget)
                    .accessibilityElement(children: .combine)
                    .help(record.title)
                }
                .disabled(model.isLoading)
                .accessibilityLabel("Open windows")
                .onChange(of: selection) { _, target in
                    if let target { reader.scrollTo(target) }
                }
                .overlay {
                    if shown.isEmpty && !model.records.isEmpty {
                        Text("No matching windows.").foregroundStyle(.secondary)
                    }
                }
            }
            HStack {
                Text(model.status).font(.callout).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("runtime.windows.status")
                Spacer()
                Button("Bring to Front", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.isLoading || selected?.canBringToFront != true)
                    .accessibilityIdentifier("runtime.windows.bringToFront")
            }
        }
        .padding().frame(minWidth: 440, minHeight: 320)
        .onAppear { model.start() }
        .onDisappear { model.stop() }
        .onChange(of: model.status) { _, message in
            guard !model.isLoading else { return }
            HvfNoticeAnnouncement.post(message)
            if model.didFocus { close() }
        }
    }
}
#endif
