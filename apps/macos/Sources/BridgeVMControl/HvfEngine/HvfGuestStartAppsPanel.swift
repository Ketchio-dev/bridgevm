#if canImport(AppKit)
import SwiftUI

/// Every Windows app the guest listed, opened from Virtual Machine > Windows Apps > All Apps…: a search field and the list;
/// choosing an app opens it in Windows and closes the sheet.
@MainActor
struct HvfGuestStartAppsPanel: View {
    @ObservedObject var apps: HvfGuestStartAppsController
    let open: @MainActor (HvfGuestStartApp) -> Void
    @State private var search = ""
    @Environment(\.dismiss) private var dismiss
    @Environment(\.hvfCloseSheet) private var closeSheet

    private func close() { if let closeSheet { closeSheet() } else { dismiss() } }

    var body: some View {
        let shown = search.isEmpty ? apps.apps : apps.apps.filter { $0.name.localizedCaseInsensitiveContains(search) }
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Windows Apps").font(.headline)
                Spacer()
                Button("Refresh") { apps.refresh() }.disabled(apps.status == .loading || apps.unavailableReason != nil)
                Button("Close") { close() }
            }
            TextField("Search apps", text: $search).textFieldStyle(.roundedBorder)
            if let reason = apps.unavailableReason ?? (apps.apps.isEmpty ? apps.statusText : nil) {
                Text(reason).foregroundStyle(.secondary).accessibilityIdentifier("runtime.windowsApps.status")
            }
            List(shown) { app in
                Button(app.name) { open(app); close() }.buttonStyle(.plain)
            }
        }
        .padding().frame(minWidth: 380, minHeight: 420)
        .onAppear { if apps.unavailableReason == nil { apps.loadIfStale() } }
    }
}
#endif
