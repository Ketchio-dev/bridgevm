#if canImport(AppKit)
import AppKit
import Combine
import SwiftUI

@MainActor
final class HvfDisplayWindowController: NSWindowController, NSWindowDelegate {
    private static var controllers: [ObjectIdentifier: HvfDisplayWindowController] = [:]

    private let sessionIdentifier: ObjectIdentifier
    let state: HvfDisplayWindowState
    private let titleObservation: AnyCancellable
    private let subtitleObservation: AnyCancellable
    private let runObservation: AnyCancellable
    private var closeQuestionOpen = false
    private var minimized = HvfMinimizePause()
    private let covered = HvfCoveredPause()
    private var coverObservation: AnyCancellable?
    let placement: HvfDisplayWindowPlacement

    /// A new display window for the session, not shown yet: where this VM's window was last
    /// (HvfDisplayWindowPlacement), or 1280x800 centred.
    init(session: HvfEngineSession, title: String) {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: NSSize(width: 1280, height: 800)),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = title
        let state = HvfDisplayWindowState(session: session)
        state.window = window
        let hostingController = NSHostingController(
            rootView: HvfLiveDisplaySurface(session: session, window: state)
        )
        if #available(macOS 13.0, *) {
            hostingController.sizingOptions = []
        }
        window.contentViewController = hostingController
        window.setContentSize(NSSize(width: 1280, height: 800))
        window.center()
        placement = HvfDisplayWindowPlacement(config: session.config)
        placement.restore(window)
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.backgroundColor = .black
        window.isReleasedWhenClosed = false

        sessionIdentifier = ObjectIdentifier(session)
        self.state = state
        titleObservation = session.$config
            .compactMap { $0.libraryContext?.config.name }
            .removeDuplicates()
            .dropFirst()
            .assign(to: \.title, on: window)
        subtitleObservation = session.agentSilenceNotice.$shown
            .combineLatest(session.$connectionState)
            .map { notice, connection in
                notice == .awaitingFirstConnection && connection == .booting ? "Waiting for Windows to connect" : ""
            }
            .removeDuplicates()
            .assign(to: \.subtitle, on: window)
        // A new run in an open window (Start after the VM stopped in App Windows) resumes a remembered mode too.
        runObservation = session.$connectionState
            .map { $0 == .stopped }
            .removeDuplicates()
            .dropFirst()
            .filter { !$0 }
            .sink { [weak state] _ in MainActor.assumeIsolated { state?.resumeRememberedAppWindows() } }
        super.init(window: window)
        window.delegate = self
        let preference = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .map { _ in UserDefaults.standard.bool(forKey: HvfCoveredPause.preferenceKey) }
            .prepend(UserDefaults.standard.bool(forKey: HvfCoveredPause.preferenceKey))
            .removeDuplicates()
        coverObservation = window.publisher(for: \.hasActiveWindowSharingSession)
            .combineLatest(preference)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.updateCover() } }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    static func hasVisibleDisplay(for session: HvfEngineSession) -> Bool {
        controllers[ObjectIdentifier(session)]?.window?.isVisible == true
    }

    /// Open Display, asked for by name for a running VM (its controls, the library's): the VM window, where App Windows
    /// ends. Quitting, the Dock and a Start show the VM window without forgetting it (`present`).
    static func open(session: HvfEngineSession, title: String) {
        forgetAppWindows(of: session)
        present(session: session, title: title)
    }

    /// App Windows is forgotten for the VM's next window, as after Leave App Windows, whether it is on, waiting for
    /// Guest Tools, or only remembered (the VM ran on while its window was closed): any of them would hide the window
    /// just asked for.
    static func forgetAppWindows(of session: HvfEngineSession) {
        HvfDisplayWindowPlacement(config: session.config).appWindows = false
        session.appWindowsPending = nil
    }

    @discardableResult
    static func present(session: HvfEngineSession, title: String) -> HvfDisplayWindowState? {
        session.appWindows?.leave() // the VM window asked for by name ends App Windows
        let identifier = ObjectIdentifier(session)

        if let controller = controllers[identifier], let window = controller.window {
            window.title = title
            reveal(window)
            return controller.state
        }

        let controller = HvfDisplayWindowController(session: session, title: title)
        controllers[identifier] = controller
        guard let window = controller.window else { return nil }
        controller.stepOff(controllers.values.compactMap(\.window).filter { $0.isVisible && !$0.styleMask.contains(.fullScreen) })
        reveal(window)
        controller.placement.reenterFullScreen(window)
        controller.state.resumeRememberedAppWindows()
        session.secondDisplay.show()
        return controller.state
    }

    /// Before the window is shown: not exactly on top of another VM's, which would look as if only one were open.
    func stepOff(_ others: [NSWindow]) {
        guard let window, !placement.fullScreen else { return }
        window.setFrameOrigin(HvfDisplayWindowPlacement.origin(of: window.frame, clearOf: others.map(\.frame)))
    }

    static func placement(for session: HvfEngineSession) -> HvfDisplayWindowPlacement? {
        controllers[ObjectIdentifier(session)]?.placement
    }

    /// The open display windows' VMs, by title: the Dock menu's (HvfDockMenu). A hidden one counts (App Windows).
    static var openStates: [HvfDisplayWindowState] {
        controllers.values.map(\.state).sorted { $0.session.displayTitle < $1.session.displayTitle }
    }

    /// Finder can be active with no main BridgeVM window. App Windows and Display 2
    /// host the framebuffer directly; skipping them sends files to the VM behind.
    static func sessionsFrontToBack(_ windows: [NSWindow]) -> [HvfEngineSession] {
        windows.compactMap { window in
            (window.windowController as? HvfDisplayWindowController)?.state.session
                ?? (window.contentView as? FBLayerView)?.session
        }
    }

    /// `makeKeyAndOrderFront` can leave an already-open auxiliary window behind
    /// the SwiftUI dashboard when the action originates in that dashboard.  The
    /// display is explicitly user-requested, so restore it and raise it even when
    /// it was minimized or belongs to another app-window ordering group.
    private static func reveal(_ window: NSWindow) {
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        window.orderFrontRegardless()
        window.makeKey()
        window.makeMain() // the Virtual Machine menu acts on the main VM window
    }

    func windowDidBecomeMain(_ notification: Notification) { HvfVirtualMachineMenuTarget.shared.became(state) }

    /// Hidden for App Windows, the window stays the one the Virtual Machine menu acts on (for Leave).
    func windowDidResignMain(_ notification: Notification) {
        if state.session.appWindows == nil { HvfVirtualMachineMenuTarget.shared.resigned(state) }
    }

    func windowDidMiniaturize(_ notification: Notification) {
        minimized.minimize(state.session, enabled: UserDefaults.standard.bool(forKey: HvfMinimizePause.preferenceKey))
    }

    func windowDidDeminiaturize(_ notification: Notification) { minimized.restore(state.session) }

    func windowDidChangeOcclusionState(_ notification: Notification) { updateCover() }

    private func updateCover() {
        guard coverObservation != nil, let window else { return }
        let hidden = !window.occlusionState.contains(.visible) && !window.hasActiveWindowSharingSession
        covered.update(state.session, covered: hidden, enabled: UserDefaults.standard.bool(forKey: HvfCoveredPause.preferenceKey))
    }

    func windowDidMove(_ notification: Notification) { saveFrame() }

    func windowDidResize(_ notification: Notification) { saveFrame() }

    private func saveFrame() {
        if let window, !state.pictureInPicture { placement.frameChanged(window) }
    }

    /// App Windows waiting for Guest Tools would hide the full-screen window: the user chose the VM window.
    func windowWillEnterFullScreen(_ notification: Notification) {
        placement.willEnterFullScreen()
        if state.pictureInPicture { state.removePictureInPictureControl() }
        state.fullScreen = true
        state.session.appWindowsPending = nil
    }

    func windowDidEnterFullScreen(_ notification: Notification) { placement.didEnterFullScreen() }

    func windowDidExitFullScreen(_ notification: Notification) { restoreWindow() }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) { restoreWindow() }

    private func restoreWindow() {
        state.fullScreen = false
        state.exitPictureInPicture()
        if let window { placement.didExitFullScreen(window) }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        let session = state.session
        guard !closeQuestionOpen else { return false }
        let plan = ControlDisplayClosePlan.make(session: session, quitting: ControlDisplayClose.quitting,
            remembered: ControlDisplayClose.remembered())
        switch plan {
        case .close: return true
        case let .apply(choice): return applyClose(choice) == .close
        case let .ask(choices):
            closeQuestionOpen = true
            let alert = ControlDisplayClose.alert(choices: choices, linux: session.isLinuxGuest, discardChanges: session.config.rollback)
            alert.beginSheetModal(for: sender) { [weak self] response in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.closeQuestionOpen = false
                    let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
                    guard choices.indices.contains(index) else { return }
                    let choice = choices[index]
                    let outcome = self.applyClose(choice)
                    guard outcome != .notApplied else { return }
                    if alert.suppressionButton?.state == .on, !(choice == .shutdown && session.config.rollback) {
                        ControlDisplayClose.remember(choice)
                    }
                    if outcome == .close { sender.close() }
                }
            }
            return false
        }
    }

    private func applyClose(_ choice: ControlDisplayCloseChoice) -> ControlDisplayClose.Outcome {
        ControlDisplayClose.apply(choice, session: state.session) { [weak self] message in
            guard let window = self?.window else { return }
            let alert = NSAlert(); alert.messageText = message
            alert.beginSheetModal(for: window)
        }
    }

    func windowWillClose(_ notification: Notification) {
        coverObservation = nil
        state.startApps.cancelOpening()
        covered.waiting?.cancel() // closing a paused window leaves it paused
        if state.pictureInPicture { state.exitPictureInPicture() }
        if let window { placement.willClose(window) }
        state.session.secondDisplay.close()
        HvfVirtualMachineMenuTarget.shared.resigned(state)
        if HvfDisplayWindowController.controllers[sessionIdentifier] === self {
            HvfDisplayWindowController.controllers[sessionIdentifier] = nil
            // SwiftUI can dismantle the old surface after the next start or even after a reopen.
            if state.session.appWindows == nil { state.session.displayResize.viewClosed() }
        }
    }
}
#endif
