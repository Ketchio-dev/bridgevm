#if canImport(AppKit)
import AppKit
import Combine
import SwiftUI

/// App Windows hides the VM window and its notices ("Guest Tools stopped responding", low disk space): while one shows,
/// the same strips show in this panel at the bottom centre of the screen's visible frame, above the Dock, or above
/// Windows' taskbar when the user shows it. The panel takes the strips' size, not the screen's: a hosting view takes
/// every click in its bounds. It never becomes key, so the app window keeps the keyboard, and it floats over the app
/// windows while BridgeVM is active only. It shows while the strips take any height, measured whenever their size
/// changes: some strips close by their own state, which no session property tells.
@MainActor
final class HvfAppWindowsNoticePanel {
    /// HvfNoticeStrip's widest, 640 pt, with its 8 pt margin on each side.
    static let width: CGFloat = 656
    /// The app's but in tests, where nothing may have made NSApp yet.
    static var appIsActive: @MainActor () -> Bool = { NSApplication.shared.isActive }

    let panel: NSPanel
    /// Whether the panel says App Windows shows no window (HvfAppWindows.emptyNotice), and whether it was closed.
    let empty = Empty()
    /// While set, the panel says why a window came back from another display and offers this.
    let offer = Offer()
    private let host: Host
    private var visibleFrame: CGRect
    /// Start, Search or a notification is open: it is where the panel would stand, so the panel waits.
    private var flyoutOpen = false
    private var activation: AnyCancellable?
    private var refreshQueued = false

    init(session: HvfEngineSession, visibleFrame: CGRect) {
        self.visibleFrame = visibleFrame
        let apps = HvfDisplayWindowController.openStates.first { $0.session === session }?.startApps
        host = Host(rootView: Content(session: session, apps: apps, empty: empty, offer: offer))
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
                        defer: true)
        panel.becomesKeyOnlyIfNeeded = true
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = .ignoresCycle
        panel.contentView = host
        // The hosting view updates while the panel is off screen too: a strip appearing or closing resizes it.
        host.onResize = { [weak self] in self?.refreshSoon() }
        activation = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.refreshSoon() } }
        refresh()
    }

    /// App Windows' screen changed (HvfAppWindowsController.useDesktop), or Windows' taskbar showed or hid below it:
    /// the panel moves with it.
    func place(in visibleFrame: CGRect) {
        guard visibleFrame != self.visibleFrame else { return }
        self.visibleFrame = visibleFrame
        refresh()
    }

    /// The last window list showed no window, or some: the empty notice shows until a window does, and once closed
    /// stays closed until then.
    func showEmpty(_ isEmpty: Bool) {
        if empty.shown != isEmpty { empty.shown = isEmpty }
        if !isEmpty, empty.dismissed { empty.dismissed = false }
    }

    func cover(byFlyout open: Bool) {
        guard open != flyoutOpen else { return }
        flyoutOpen = open
        refresh()
    }

    func close() {
        activation = nil
        host.onResize = nil
        panel.orderOut(nil)
        panel.close()
    }

    private func refreshSoon() {
        guard !refreshQueued else { return }
        refreshQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            refreshQueued = false
            refresh()
        }
    }

    private func refresh() {
        guard activation != nil else { return } // closed
        host.layoutSubtreeIfNeeded()
        let height = host.fittingSize.height
        guard height > 0, !flyoutOpen, Self.appIsActive() else { panel.orderOut(nil); return }
        let frame = CGRect(x: visibleFrame.midX - Self.width / 2, y: visibleFrame.minY, width: Self.width,
                           height: height)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
        if !panel.isVisible { panel.orderFront(nil) }
    }

    final class Empty: ObservableObject {
        @Published var shown = false
        @Published var dismissed = false
    }

    final class Offer: ObservableObject {
        @Published var move: (@MainActor () -> Void)?
    }

    /// Over the hidden VM window's strips, which say nothing while App Windows is on (HvfLiveDisplaySurface), and
    /// App Windows' own: no window to show.
    fileprivate struct Content: View {
        let session: HvfEngineSession
        let apps: HvfGuestStartAppsController?
        @ObservedObject var empty: Empty
        @ObservedObject var offer: Offer

        private var oneDisplay: String {
            HvfAppWindows.oneDisplayNotice + (session.config.offersRetinaResolution && !session.config.usesSecondDisplay
                ? HvfAppWindows.twoDisplaysHint : "")
        }

        var body: some View {
            VStack(spacing: 0) {
                if let move = offer.move {
                    HvfNoticeStrip(identifier: "bridgevm.appWindows.display", title: "App Windows display notice",
                                   announcement: oneDisplay, dismiss: { offer.move = nil }) {
                        Label {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(oneDisplay).fixedSize(horizontal: false, vertical: true)
                                Button(HvfAppWindows.moveAllTitle, action: move)
                                    .accessibilityIdentifier("bridgevm.appWindows.display.move")
                            }
                        } icon: {
                            Image(systemName: "display.2").foregroundStyle(.secondary)
                        }
                    }
                }
                HvfDisplayNoticeStrips(session: session)
                if empty.shown && !empty.dismissed { EmptyStrip(session: session, empty: empty) }
                if let apps { HvfOpeningAppNotice(apps: apps) }
                // Copy Files to VM and Open With. A drop on an app window shows its notice there.
                HvfObserving(session.fileDrops) { drops in
                    if drops.noticeWindow == nil { HvfFileDropNoticeView(drops: drops, margin: 8) }
                }
            }
            .frame(width: HvfAppWindowsNoticePanel.width)
            .environment(\.hvfAnnouncesNotices, true)
        }
    }

    /// No window to show; while the VM is paused (no app window shows the paused overlay then), with Resume.
    fileprivate struct EmptyStrip: View {
        @ObservedObject var session: HvfEngineSession
        @ObservedObject var empty: Empty

        var body: some View {
            let paused = session.pause.holdsInput
            let text = paused ? HvfAppWindows.emptyPausedNotice : HvfAppWindows.emptyNotice
            HvfNoticeStrip(identifier: "bridgevm.appWindows.empty", title: "App Windows notice", announcement: text,
                           dismiss: { empty.dismissed = true }) {
                Label {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(text).fixedSize(horizontal: false, vertical: true)
                        if paused {
                            Button("Resume") { _ = session.requestResume() }
                                .disabled(!session.pause.showsResume)
                                .accessibilityIdentifier("bridgevm.appWindows.empty.resume")
                        }
                    }
                } icon: {
                    Image(systemName: paused ? "pause.circle" : "macwindow").foregroundStyle(.secondary)
                }
            }
        }
    }

    private final class Host: NSHostingView<Content> {
        var onResize: (@MainActor () -> Void)?

        // macOS 26 reports a strip appearing here; macOS 15 instead resizes the panel to the strips (sizingOptions),
        // while it is off screen too (CI: the panel became 656x47 at 0,0 and was never shown).
        override func invalidateIntrinsicContentSize() {
            super.invalidateIntrinsicContentSize()
            onResize?()
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            onResize?()
        }
    }
}
#endif
