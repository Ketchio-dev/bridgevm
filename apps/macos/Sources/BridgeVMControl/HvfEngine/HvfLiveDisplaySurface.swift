#if canImport(AppKit)
import SwiftUI

/// The VM window's content. Nothing of the app's own sits over Windows but the notices and the
/// paused overlay: the VM's actions, Guest windows included, are in the menu bar's Virtual Machine menu.
struct HvfLiveDisplaySurface: View {
    @ObservedObject var session: HvfEngineSession
    @ObservedObject var window: HvfDisplayWindowState

    init(session: HvfEngineSession, window: HvfDisplayWindowState? = nil) {
        _session = ObservedObject(wrappedValue: session)
        _window = ObservedObject(wrappedValue: window ?? HvfDisplayWindowState(session: session))
    }

    var body: some View {
        HvfFramebufferView(session: session)
            .background(Color.black)
            .overlay { HvfStartupDisplayOverlay(session: session, window: window) }
            .overlay { HvfAsleepDisplayOverlay(session: session) }
            .overlay { HvfPausedDisplayOverlay(session: session) }
            .overlay(alignment: .top) {
                // Hidden in App Windows: its notice panel says them then (HvfAppWindowsNoticePanel).
                HvfDisplayNoticeStrips(session: session).environment(\.hvfAnnouncesNotices, session.appWindows == nil)
            }
            .overlay(alignment: .top) { HvfMouseCaptureNotice(session: session) }
            .overlay(alignment: .bottom) {
                VStack(spacing: 0) {
                    HvfOpeningAppNotice(apps: window.startApps)
                    HvfFileDropNoticeView(drops: session.fileDrops)
                }
            }
            .environment(\.hvfLinuxGuest, session.isLinuxGuest)
            .sheet(isPresented: $window.showsSettings) { HvfVMSettingsSheet(session: session) }
            .sheet(isPresented: $window.showsWindowInventory) { HvfWindowInventoryPanel(session: session) }
            .sheet(isPresented: $window.showsAllApps) {
                HvfGuestStartAppsPanel(apps: window.startApps) { [window] in window.perform(.startApp($0)) }
            }
    }
}

struct HvfOpeningAppNotice: View {
    @ObservedObject var apps: HvfGuestStartAppsController

    var body: some View {
        if let app = apps.opening {
            HStack(spacing: 8) {
                Label("Waiting to open “\(app.name)” in Windows…", systemImage: "app")
                    .lineLimit(2)
                Button("Cancel", action: apps.cancelOpening)
                    .fixedSize()
                    .help("Keep Windows running without opening this app.")
                    .accessibilityLabel("Cancel opening \(app.name)")
                    .accessibilityIdentifier("bridgevm.runtime.start-app.cancel")
            }
            .font(.callout)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .padding(12)
        }
    }
}
#endif
