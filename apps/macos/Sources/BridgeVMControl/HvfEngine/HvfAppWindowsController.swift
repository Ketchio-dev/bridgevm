import Combine
import CoreGraphics
import Foundation
import BridgeVMWindowProtocol
#if canImport(AppKit)
import AppKit
#endif

/// One Mac window showing one guest window. Its close button only reports `.close`; it closes when told.
@MainActor
protocol HvfAppMacWindow: AnyObject {
    /// The guest window moved, was resized, renamed, minimized or restored.
    func update(_ window: HvfAppWindow, frame: CGRect, crop: CGRect)
    /// Directly behind `other`, so the Mac stacks the app windows as Windows does: with each guest window over the
    /// same spot of the screen, the part another guest window covers is covered on the Mac too.
    func order(behind other: any HvfAppMacWindow)
    /// To the front of the Mac's windows without becoming key, as the window Windows keeps above the one made key.
    func orderFront()
    /// Windows brought this window to the front (Alt+Tab, a click it handled, an app that activated itself): make
    /// it the key window if BridgeVM is the active app, without reporting `.becameKey` back. True if it became key.
    func activate() -> Bool
    func discardMarkedText()
    /// Windows answered the frame this window asked it for (WINBOUNDS): where it put the window comes with its move
    /// notice, and the window ends there.
    func windowsAnswered()
    /// Its app's icon, for its tile in the Dock.
    func setIcon(_ icon: CGImage)
    func close()
}

/// Makes the Mac windows of App Windows: in the app an NSWindow with a crop view of the session's frames, in tests a fake.
@MainActor
protocol HvfAppWindowFactory: AnyObject {
    /// A window at `frame` (Mac screen points) showing `crop` of the guest desktop (HvfAppWindowsDesktop.crop), not on
    /// screen while `window.minimized`. Only `window.guestFrame` is opaque; the rest of the crop, Windows' invisible
    /// resize border, is see-through and still takes the pointer, so Windows resizes the window from there. An owned
    /// window or popup is a child of its `owner`'s Mac window: above it, and moving and hiding with it. It reports what
    /// the user does through `act`.
    func makeWindow(for window: HvfAppWindow, frame: CGRect, crop: CGRect, owner: (any HvfAppMacWindow)?,
                    act: @escaping @MainActor (HvfAppWindowAction) -> Void) -> any HvfAppMacWindow
}

/// One session's App Windows: the guest desktop takes a Mac screen's size, the taskbar hides (unless the user shows it:
/// `showTaskbar`), the VM window hides while the VM keeps running, and each listed guest window gets a Mac window, an
/// owned one (a dialog, a menu) as a child of its owner's. A WINCHANGED that only moves listed windows (`move=` tokens)
/// moves their Mac windows at once; at any other the list is asked again, or every `fallbackInterval` until the agent's
/// watch has started or sent one, never twice at a time. The run's end or a failed list ends the mode. A Windows
/// restart (a guest reset) ends it while Windows starts, in the VM window, and it comes back once Guest Tools runs
/// again; a Guest Tools restart alone sets the new agent up again. The hidden VM window's notices show in a panel of
/// their own.
@MainActor
final class HvfAppWindowsController {
    /// Set by the Mac window glue; until then the menu item stays off.
    static var makeFactory: (@MainActor (HvfEngineSession) -> any HvfAppWindowFactory)?
    static let fallbackInterval: TimeInterval = 0.5

    private(set) var isActive = false
    /// Virtual Machine › Show Windows Taskbar: Windows shows its taskbar while the mode runs (`showTaskbar`).
    private(set) var showsTaskbar = false
    /// Why the mode ended on its own, in one sentence.
    var onNotice: (@MainActor (String) -> Void)?
    /// An app window became key: the Virtual Machine menu acts on this VM.
    var onKeyWindow: (@MainActor () -> Void)?
    /// The desktop of the screen the mode is on as it is now, read when the Mac screens change (set by the glue).
    var screenDesktop: (@MainActor () -> HvfAppWindowsDesktop?)?
    /// For a point on a Mac display other than the mode's, what makes that display the mode's (set by the glue).
    var otherDisplay: (@MainActor (CGPoint) -> (@MainActor () -> Void)?)?
    private weak var session: HvfEngineSession?
    private let factory: any HvfAppWindowFactory
    private(set) var desktop: HvfAppWindowsDesktop
    /// With the VM's second display (HvfSecondDisplay), the Mac screen that shows it: another one, or the same when the
    /// Mac has only one, where the windows of both displays then show. Read as `screenDesktop` is.
    var secondDesktop: (@MainActor () -> HvfAppWindowsDesktop?)?
    private(set) var second: HvfAppWindowsDesktop?
    private var previousSecond: (view: HvfDisplayResizeRequest.View?, open: Bool)?
    /// Shows the VM window, or hides it and says when it has gone.
    private let showVMWindow: @MainActor (Bool, @escaping @MainActor () -> Void) -> Void
    private var previousView: HvfDisplayResizeRequest.View?
    private var listed: [HvfAppWindow] = [] // every window of the last list, with the moves since
    private var windows: [HvfAppWindow] = [] // the shown ones (HvfAppWindows.shown)
    private var macWindows: [String: any HvfAppMacWindow] = [:]
    /// The Mac can reverse a minimize or restore before Windows lists it. Keep the last request until the
    /// Mac window follows Windows again, without changing the guest state used to diff the next list.
    private var requestedMinimized: [String: Bool] = [:]
    /// While a list is applied, and whether AppKit picked a key window meanwhile: it does when the key one closes. The
    /// user chose nothing, so Windows is told nothing (a WINFOCUS took the keys from the window Windows had just put
    /// in front, such as an app's main window after its splash screen), and Windows' foreground window is made key.
    private var applying = false
    private var appKitPickedKey = false
    /// The app window last key on the Mac, and whether Windows put another in front while the user was in another Mac
    /// app (a started app's first window). AppKit makes the old one key as the user comes back; told to Windows, that
    /// put the new app behind it.
    private var macKey: String?
    private var missedFront = false
    private var restoredKey = false
    private var wasListed = false
    /// The windows whose icon was asked for, as they are first minimized, and did not fail to come.
    private var iconsAsked: Set<String> = []
    /// How often, by window. The agent waits up to a second for each, so an icon that never comes is given up.
    private var iconTries: [String: Int] = [:]
    private var pending: HvfWindowInventoryRequest?
    private var staleList = false
    private(set) var checkingPaste = false
    private var listAgain = false
    /// Windows maximizing or restoring the window that has the focus tells only that it moved (the watch hears no
    /// state change), and a row's `resize=1` comes with lists only: a size change asks for a list once the moves
    /// settle for `relistDelay`, so Window › Move & Resize resizes the windows Windows lets the user resize, and only
    /// those. One list after a drag at a window's edge, not one per move.
    private var relist: DispatchWorkItem?
    static var relistDelay: TimeInterval = 0.3
    private var watchSeen = false
    private var nextFallback = Date.distantPast
    /// Lists that failed in a row: one Windows could not answer (busy past the agent's two seconds) is asked again
    /// after `fallbackInterval`; the third ends the mode.
    private var failedLists = 0
    private var observations: Set<AnyCancellable> = []
    #if canImport(AppKit)
    /// The hidden VM window's notices, on screen while one shows.
    private(set) var notices: HvfAppWindowsNoticePanel?
    #endif

    init(session: HvfEngineSession, factory: any HvfAppWindowFactory, desktop: HvfAppWindowsDesktop,
         showVMWindow: @escaping @MainActor (Bool, @escaping @MainActor () -> Void) -> Void) {
        self.session = session
        self.factory = factory
        self.desktop = desktop
        self.showVMWindow = showVMWindow
    }

    /// Windows runs and Guest Tools takes control lines.
    static func canEnter(_ session: HvfEngineSession) -> Bool {
        guard case .connected = session.connectionState else { return false }
        return session.serviceStarted && !session.pause.holdsInput
    }

    /// False when the mode could not start; a list that fails at once ends it with a notice.
    @discardableResult
    func enter() -> Bool {
        guard !isActive, let session, session.appWindows == nil, Self.canEnter(session) else { return false }
        isActive = true
        session.appWindows = self
        // App windows map their crops onto the Mac desktop, not a scaled VM window.
        if session.keepsGuestResolution { session.keepsGuestResolution = false }
        failedLists = 0
        watchSeen = false // entered again after a Windows restart: the new agent's watch has not started yet
        previousView = session.displayResize.view
        if let now = screenDesktop?() { desktop = now } // the screen may have changed while the mode waited
        session.displayViewResized(to: desktop.points, scale: desktop.backingScale, settled: true)
        adoptSecondDisplayIfAvailable(session)
        session.sendCtl(shellBar)
        session.sendCtl(GuestWindowWire.watchOn)
        // The panel after the VM window's sheet has closed: made before, its hosting view left an open Settings sheet's
        // draft behind, refusing Start.
        showVMWindow(false) { [weak self] in
            #if canImport(AppKit)
            guard let self, isActive, notices == nil, let session = self.session else { return }
            notices = HvfAppWindowsNoticePanel(session: session, visibleFrame: noticeFrame())
            updateNotices()
            #endif
        }
        #if canImport(AppKit)
        #endif
        // Bumps at every guest reset record and when the run ends (HvfGuestRestart.guestBootChanged): the session
        // enters the mode again after a restart and drops the wait when the run ends.
        session.$guestBoot.dropFirst().sink { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.leave()
                self.session?.appWindowsPending = self
            }
        }.store(in: &observations)
        #if canImport(AppKit)
        let notifications = NotificationCenter.default
        notifications.publisher(for: NSApplication.didChangeScreenParametersNotification).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.screensChanged() } }.store(in: &observations)
        notifications.publisher(for: NSApplication.didResignActiveNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.closeFlyout() } }.store(in: &observations)
        // On the next turn: AppKit has chosen its key window by then.
        notifications.publisher(for: NSApplication.didBecomeActiveNotification).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.cameBack() } }.store(in: &observations)
        #endif
        requestList()
        return true
    }

    /// The user is back from another Mac app: if AppKit made the old app window key again, the one Windows put in front
    /// meanwhile becomes key instead. A click on another window still reaches Windows, which brings that one forward.
    private func cameBack() {
        if missedFront, restoredKey, let foreground = Self.front(of: windows), macWindows[foreground]?.activate() == true { macKey = foreground }
        missedFront = false
        restoredKey = false
    }

    /// The user went to another Mac app: Windows cannot tell, and an open Start stayed on the Mac's screen. The front
    /// app window gets Windows' focus, as after a click on it, and Windows closes the flyout.
    private func closeFlyout() {
        guard let session, windows.contains(where: \.openFlyout),
              let front = windows.first(where: { !$0.popup && !$0.minimized }) else { return }
        session.sendCtlAfterInput("WINFOCUS \(front.id)") { $0.hasPrefix("WINFOCUS ") }
    }

    /// The Mac screen changed (the Dock, its resolution, the display itself): the guest desktop takes the new size,
    /// each Mac window its new place (owners first: AppKit moves a child window with its parent), and the windows are
    /// listed again, as Windows moves them to fit its new desktop.
    func useDesktop(_ next: HvfAppWindowsDesktop, second nextSecond: HvfAppWindowsDesktop? = nil) {
        let nextSecond = second == nil ? nil : nextSecond ?? second
        guard next != desktop || nextSecond != second else { return }
        func remapped(_ old: HvfAppWindowsDesktop?, _ new: HvfAppWindowsDesktop?) -> Bool {
            old?.pixels != new?.pixels || old?.visibleFrame.size != new?.visibleFrame.size
        }
        // Moves held behind input are already in guest pixels. A new desktop size or scale
        // invalidates them; a change of screen origin alone does not.
        if isActive, remapped(desktop, next) || remapped(second, nextSecond) {
            session?.inputDriver.dropAfterInput { $0.hasPrefix("WINBOUNDS ") }
        }
        desktop = next
        second = nextSecond
        #if canImport(AppKit)
        notices?.place(in: noticeFrame())
        #endif
        guard isActive, let session else { return }
        session.displayViewResized(to: next.points, scale: next.backingScale, settled: true)
        sizeSecond()
        for window in windows.filter({ $0.owner == nil }) + windows.filter({ $0.owner != nil }) { place(window) }
        requestList()
    }

    private func screensChanged() {
        if let next = screenDesktop?() { useDesktop(next, second: secondDesktop?()) }
    }

    /// On resume, INPUTCAPS can advertise display2 after SERVICE has already brought App Windows back.
    private func adoptSecondDisplayIfAvailable(_ session: HvfEngineSession) {
        guard second == nil, session.secondDisplay.available else { return }
        second = secondDesktop?() ?? desktop
        previousSecond = (session.secondDisplay.resize.view, session.secondDisplay.window != nil)
        session.secondDisplay.close()
        sizeSecond()
        if secondPlace != nil { apply(shown()) }
    }

    /// The display2 capability means the agent understands DISPLAY2. Only WINLIST confirms a usable display.
    fileprivate var secondPlace: CGRect? { second == nil ? nil : session?.secondDisplay.place }

    private func sizeSecond() {
        guard let second else { return }
        session?.secondDisplay.viewResized(to: second.points, scale: second.backingScale, settled: true)
    }

    /// Where a drag that began in an app window is, when Windows has two displays: the display and its guest pixel, on
    /// the Mac screen under the pointer or the nearest one. The Mac's screens need not lie as Windows' displays do.
    func pointer(at point: CGPoint, from display: HvfGuestDisplay) -> (display: HvfGuestDisplay, pixel: CGPoint, size: CGSize)? {
        guard let second, secondPlace != nil else { return nil }
        func distance(_ desktop: HvfAppWindowsDesktop) -> CGFloat {
            let frame = desktop.visibleFrame
            return hypot(max(frame.minX - point.x, 0, point.x - frame.maxX), max(frame.minY - point.y, 0, point.y - frame.maxY))
        }
        let toFirst = distance(desktop), toSecond = distance(second)
        let on = toFirst == toSecond ? display : toFirst < toSecond ? .first : .second
        let under = on == .first ? desktop : second
        return (on, under.pixel(at: point), under.pixels)
    }

    private func desktop(of window: HvfAppWindow) -> HvfAppWindowsDesktop {
        window.display == .second ? second ?? desktop : desktop
    }

    /// The windows that get a Mac window, each in the pixels of the display that has most of it.
    private func shown() -> [HvfAppWindow] {
        let windows = HvfAppWindows.shown(listed)
        guard let secondPlace else { return windows }
        return windows.map { $0.on(second: secondPlace, first: desktop.pixels) }
    }

    func leave(notice: String? = nil) {
        guard isActive else { return }
        isActive = false
        if checkingPaste { session?.cancelPendingPaste("left App Windows") }
        checkingPaste = false
        observations = []
        macKey = nil
        missedFront = false
        restoredKey = false
        pending = nil
        listAgain = false
        relist?.cancel()
        relist = nil
        if let session {
            if session.appWindows === self { session.appWindows = nil }
            // A move still held behind typed text is in this desktop's pixels, not the VM window's.
            session.inputDriver.dropAfterInput { $0.hasPrefix("WINBOUNDS ") }
            if session.serviceStarted {
                session.sendCtl(GuestWindowWire.shellBarShow)
                session.sendCtl(GuestWindowWire.watchOff)
            }
        }
        for window in macWindows.values { window.close() }
        macWindows = [:]
        requestedMinimized = [:]
        wasListed = false
        iconsAsked = []; iconTries = [:]
        listed = []
        windows = []
        #if canImport(AppKit)
        notices?.close()
        notices = nil
        #endif
        if let session, let previousView {
            session.displayViewResized(to: previousView.points, scale: previousView.scale, settled: true)
        }
        if let session, let previousSecond {
            if let view = previousSecond.view {
                session.secondDisplay.viewResized(to: view.points, scale: view.scale, settled: true)
            } else {
                session.secondDisplay.restoreWindowlessSize()
            }
            if previousSecond.open { session.secondDisplay.show() }
        }
        previousSecond = nil
        second = nil
        session?.secondDisplay.place = nil
        showVMWindow(true) {}
        if let notice { onNotice?(notice) }
    }

    /// The session's run.log lines of one poll.
    func consume(_ lines: [String]) {
        guard isActive, let session else { return }
        if lines.contains(where: GuestWindowWire.agentRestarted) {
            adoptSecondDisplayIfAvailable(session)
            setUpRestartedAgent()
            return
        }
        if lines.contains(where: GuestWindowWire.watchStarted) { watchSeen = true }
        for id in lines.compactMap(GuestWindowWire.boundsAnswered) { macWindows[id]?.windowsAnswered() }
        let now = session.guestNow()
        // In run.log's order: the agent reads a move's frame as it writes the notice, so a move before the list's
        // reply is older than the list, and one after it newer.
        var from = 0
        for (index, line) in lines.enumerated() where GuestWindowWire.isChangedNotice(line) {
            guard listed(lines[from..<index], now: now) else { return }
            from = index + 1
            watchSeen = true
            if !move(GuestWindowWire.moves(in: line)) { listAgain = true }
        }
        guard listed(lines[from...], now: now) else { return }
        // Use every move in the capabilities batch before remapping the windows to their framebuffers.
        adoptSecondDisplayIfAvailable(session)
        // A display took its size: Windows may have moved its second display, which only a list tells.
        if second != nil, lines.contains(where: { $0.contains("BVDISPLAY") }) { listAgain = true }
        let due = now >= nextFallback
        if pending == nil, !session.inputDriver.focusPending,
           failedLists > 0 ? due : listAgain || (!watchSeen && due) { requestList() }
    }

    /// Applies the list under way if `lines` end it; false when it failed and the mode ended.
    private func listed(_ lines: ArraySlice<String>, now: Date) -> Bool {
        guard let result = pending?.consume(lines: Array(lines), now: now) else { return true }
        pending = nil
        nextFallback = now.addingTimeInterval(Self.fallbackInterval)
        switch result {
        case let .success(records):
            failedLists = 0
            let previous = listed.first(where: \.foreground)
            listed = records.map(HvfAppWindow.init)
            if let place = records.first?.secondDisplay { session?.secondDisplay.place = place }
            // Resize and move replies are still useful while a Mac click waits behind text.
            // Only the foreground is stale. Refresh it once the click has gone through.
            if staleList || session?.inputDriver.focusPending == true {
                for index in listed.indices { listed[index].foreground = listed[index].id == previous?.id }
                listAgain = true
            } else if checkingPaste {
                checkingPaste = false
                // System dialogs are never key on the Mac. A paste meant for an open
                // dialog must not follow it back to the editor when the dialog closes.
                let target = previous?.popup == true ? previous?.id : macKey ?? previous?.id
                if let target, !listed.contains(where: { $0.foreground && ($0.id == target || $0.openFlyout) }) {
                    session?.cancelPendingPaste("window focus not confirmed")
                }
            }
            apply(shown())
            return true
        case let .failure(error):
            NSLog("App windows list failed: %@", String(describing: error))
            failedLists += 1
            if failedLists < 3, error != .expired { return true }
            leave(notice: HvfAppWindows.listFailedNotice)
            return false
        }
    }

    /// Windows only moved or resized listed windows: their Mac windows and crops follow without a list (owned
    /// windows too, through `apply`), and a popup its owner moved off gets one. False for anything else, a window not
    /// listed or minimized included.
    private func move(_ moves: [(id: String, frame: CGRect, outer: CGRect)]) -> Bool {
        guard !moves.isEmpty else { return false }
        var next = listed
        var resized = false
        for move in moves {
            guard let index = next.firstIndex(where: { $0.id == move.id && !$0.minimized }) else { return false }
            resized = resized || next[index].guestFrame.size != move.frame.size
            next[index].guestFrame = move.frame
            next[index].outerFrame = move.outer
        }
        listed = next
        apply(shown())
        if resized { listOnceSettled() }
        return true
    }

    private func listOnceSettled() {
        relist?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isActive else { return }
                self.relist = nil
                self.requestList()
            }
        }
        relist = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.relistDelay, execute: work)
    }

    /// From a Mac window, through the factory's `act`. Every verb can move Windows' foreground (WINFOCUS; WINRESTORE
    /// activates; minimizing or closing the foreground window activates another, and a close may ask to save), so it
    /// waits for ordered input routed before it: text typed into one window never lands in the next. Only the newest
    /// of focus changes with nothing typed between them goes.
    func act(_ action: HvfAppWindowAction, on id: String) {
        guard isActive, let session, let window = windows.first(where: { $0.id == id }) else { return }
        if action == .becameKey {
            onKeyWindow?()
            let restored = id == macKey || macKey.flatMap { macWindows[$0] } == nil
            macKey = id
            if applying { appKitPickedKey = true; return }
            if missedFront, restored { restoredKey = true; return } // cameBack
            missedFront = false
        }
        if case let .dragged(point) = action { offerDisplay(at: point); return }
        if case let .moved(mac) = action {
            offerDisplay(at: CGPoint(x: mac.midX, y: mac.midY))
            // Windows moves the window there (WINBOUNDS takes the visible frame) and says so; the newest Mac frame wins,
            // even one back where Windows last listed it (a move there and back). Not a window Windows minimized.
            guard !window.minimized else { return }
            let from = desktop(of: window), middle = CGPoint(x: mac.midX, y: mac.midY)
            let to = pointer(at: middle, from: window.display)?.display ?? .first
            var frame = to == window.display ? from.guestFrame(for: window, macFrame: mac)
                : (to == .second ? second ?? desktop : desktop).guestFrame(arriving: window, from: from, macFrame: mac)
            if to == .second, let secondPlace { frame = frame.offsetBy(dx: secondPlace.minX, dy: secondPlace.minY) }
            let prefix = "WINBOUNDS \(window.id) "
            session.sendCtlAfterInput(prefix + "\(Int(frame.minX)) \(Int(frame.minY)) \(Int(frame.width)) \(Int(frame.height))") {
                $0.hasPrefix(prefix)
            }
            return
        }
        guard let verb = HvfAppWindows.verb(for: action, on: window, requestedMinimized: requestedMinimized[id]) else { return }
        let focus = action == .becameKey
        let sent = session.sendCtlAfterInput(verb) { focus && $0.hasPrefix("WINFOCUS ") }
        if sent, action == .miniaturize || action == .deminiaturize {
            requestedMinimized[id] = action == .miniaturize
        }
    }

    /// The user took a window to another Mac display: the notice panel says why it comes back and offers to move
    /// App Windows there.
    private func offerDisplay(at point: CGPoint) {
        #if canImport(AppKit)
        let use = otherDisplay?(point)
        notices?.offer.move = use.map { use in
            { [weak self] in
                self?.notices?.offer.move = nil
                use()
                self?.screensChanged()
            }
        }
        #endif
    }

    /// Virtual Machine › Show/Hide Windows Taskbar: Windows shows its taskbar, which then is listed (its `bar=1` row)
    /// and gets a Mac window at the bottom of the screen, with the tray's icons and their menus; or hides it again. The
    /// taskbar takes its space back from the apps while shown. Before the mode runs, only kept.
    func showTaskbar(_ shown: Bool) {
        guard shown != showsTaskbar else { return }
        showsTaskbar = shown
        session?.objectWillChange.send() // the Virtual Machine menu says Show or Hide
        guard isActive, let session else { return }
        session.sendCtl(shellBar)
        requestList()
    }

    private var shellBar: String { showsTaskbar ? GuestWindowWire.shellBarShow : GuestWindowWire.shellBarHide }

    /// Guest Tools started again in the same Windows (an update, a crash): the new agent shows the taskbar again (its
    /// restore marker) and watches no windows, and a list asked of the old one gets no answer. The Mac windows stay.
    private func setUpRestartedAgent() {
        guard let session else { return }
        pending = nil
        watchSeen = false
        session.sendCtl(shellBar)
        session.sendCtl(GuestWindowWire.watchOn)
        requestList()
    }

    /// A list already on the wire predates the click. Following it could steal the
    /// Mac key window and commit text the user just started typing in the new one.
    func outdatePendingList() {
        if pending != nil { staleList = true }
    }

    func checkPasteTarget() {
        checkingPaste = true
        outdatePendingList()
        requestList()
    }

    private func requestList() {
        guard let session else { return }
        guard pending == nil else { listAgain = true; return }
        listAgain = false
        let request = HvfWindowInventoryRequest(now: session.guestNow())
        guard session.sendCtl(request.command) else { leave(notice: HvfAppWindows.listFailedNotice); return }
        pending = request
        staleList = false
    }

    private func apply(_ next: [HvfAppWindow]) {
        let changes = HvfAppWindows.changes(from: windows, to: next)
        let foreground = Self.front(of: windows), stack = Self.stack(of: windows)
        let front = Self.front(of: next)
        // Windows already moved focus. Resigning key would commit the old view's composition
        // into the new window. Do this before a minimize or close can also trigger a resign.
        // A list confirming a Mac click, however, must keep input typed after that click.
        let inputTarget = next.first { $0.foreground && !$0.minimized && !$0.openFlyout }?.id
        if wasListed, let inputTarget, inputTarget != windows.first(where: { $0.foreground })?.id, inputTarget != macKey {
            if let previous = macKey ?? foreground { macWindows[previous]?.discardMarkedText() }
            session?.cancelPendingPaste("window focus changed")
        }
        wasListed = true
        windows = next // first: a window the factory miniaturizes to follow the guest reports it, and sends nothing
        applying = true
        appKitPickedKey = false
        defer { applying = false }
        var made: Set<String> = []
        for change in changes {
            switch change {
            case let .open(window):
                let id = window.id, desktop = desktop(of: window), crop = desktop.crop(for: window)
                made.insert(id)
                macWindows[id] = factory.makeWindow(for: window, frame: desktop.macFrame(for: crop), crop: crop,
                                                    owner: window.owner.flatMap { macWindows[$0] }) {
                    [weak self] action in self?.act(action, on: id)
                }
            case let .update(window):
                if window.minimized { discardPendingMove(window.id) }
                place(window)
            case let .close(id):
                discardPendingMove(id)
                requestedMinimized[id] = nil
                macWindows.removeValue(forKey: id)?.close()
                iconsAsked.remove(id); iconTries[id] = nil
            }
        }
        // Follow Windows' focus once per change, so a Mac click elsewhere is not undone by an unchanged list. A popup
        // is never made key, a foreground shell flyout neither: the key window's keys reach Windows' foreground anyway.
        // A foreground window made again is made key again. First: making it key brings it to the front of the Mac's
        // windows, over a notification or an always-on-top window Windows keeps above it, so the restack follows.
        let activated = front.map { $0 != foreground || made.contains($0) || appKitPickedKey } ?? false
        // Made key here, the Virtual Machine menu acts on this VM too, as after a click (`.becameKey`).
        let madeKey = activated && front.flatMap { macWindows[$0] }?.activate() == true
        if madeKey { onKeyWindow?(); macKey = front }
        if activated || front == nil {
            missedFront = front != nil && !madeKey && !HvfAppWindowsNoticePanel.appIsActive()
        }
        // The list is front first. Restack when Windows' order changed, not only when a window opens, and when a window
        // was made again in its place (it opens in front) or made key. Child windows stay above their owners; an open
        // shell flyout (Start, Search) is listed first, so it stays above them all.
        let shown = Self.stack(of: next)
        if shown != stack || !made.isDisjoint(with: shown) || activated {
            let ordered = shown.compactMap { macWindows[$0] }
            // Made key, a window comes in front of all the Mac's windows (another VM's, the library): what Windows
            // lists above it (the taskbar, a notification) comes along, else the window would stack behind it there.
            if madeKey { ordered.first?.orderFront() }
            for (front, back) in zip(ordered, ordered.dropFirst()) { back.order(behind: front) }
        }
        updateNotices()
        for window in next where window.minimized && iconsAsked.insert(window.id).inserted {
            iconTries[window.id, default: 0] += 1
            session?.sendCtl(HvfAppWindows.iconVerb + window.id)
        }
    }

    /// A resize waiting for a key receipt must not overwrite Windows’ restored frame.
    private func discardPendingMove(_ id: String) {
        let prefix = "WINBOUNDS \(id) "
        session?.inputDriver.dropAfterInput { $0.hasPrefix(prefix) }
    }

    /// The agent's answer to a WINICON. Without an icon the Dock keeps its own picture, and the next list asks again,
    /// three times in all: Windows' shell can take longer than the agent waits for the first one.
    func iconReported(_ body: String, label: String) {
        guard label.hasPrefix(HvfAppWindows.iconVerb) else { return }
        let id = String(label.dropFirst(HvfAppWindows.iconVerb.count))
        if let icon = HvfAppWindows.icon(body) {
            macWindows[id]?.setIcon(icon)
        } else if iconTries[id, default: 0] < 3 {
            iconsAsked.remove(id)
        }
    }

    /// The window Windows has in front, unless that is a popup.
    private static func front(of windows: [HvfAppWindow]) -> String? {
        windows.first { $0.foreground && !$0.minimized && !$0.popup }?.id
    }

    /// The windows the Mac stacks, front first; an owned one goes with its owner.
    private static func stack(of windows: [HvfAppWindow]) -> [String] {
        windows.filter { !$0.minimized && $0.owner == nil }.map(\.id)
    }

    private func updateNotices() {
        #if canImport(AppKit)
        notices?.place(in: noticeFrame())
        notices?.showEmpty(wasListed && windows.allSatisfy(\.taskbar))
        // Start or a notification is open: Start's bottom row is where the panel stands.
        notices?.cover(byFlyout: windows.contains { $0.popup && $0.owner == nil && !$0.minimized && !$0.taskbar })
        #endif
    }

    private func place(_ window: HvfAppWindow) {
        requestedMinimized[window.id] = nil
        let desktop = desktop(of: window), crop = desktop.crop(for: window)
        macWindows[window.id]?.update(window, frame: desktop.macFrame(for: crop), crop: crop)
    }

    /// Where the notice panel stands: the screen's visible frame, above the taskbar's Mac window while it shows there.
    private func noticeFrame() -> CGRect {
        let frame = desktop.visibleFrame
        guard let bar = windows.first(where: { $0.taskbar && !$0.minimized }) else { return frame }
        let top = desktop.macFrame(for: desktop.crop(for: bar)).maxY
        guard top > frame.minY, top < frame.midY else { return frame }
        return CGRect(x: frame.minX, y: top, width: frame.width, height: frame.maxY - top)
    }
}

#if canImport(AppKit)
extension HvfDisplayWindowState {
    /// Virtual Machine > Enter/Leave App Windows: the guest desktop takes the VM window's screen. The VM keeps the
    /// choice (HvfDisplayWindowPlacement.appWindows): its next window enters App Windows once Guest Tools runs.
    func toggleAppWindows() {
        let placement = HvfDisplayWindowPlacement(config: session.config)
        // Forgotten first: leaving shows the VM window, and a new one resumes a remembered mode.
        if let active = session.appWindows { placement.appWindows = false; active.leave(); return }
        if session.appWindowsPending != nil { placement.appWindows = false; session.appWindowsPending = nil; return }
        guard let controller = makeAppWindows() else { return }
        exitPictureInPicture()
        if controller.enter() { placement.appWindows = true } else { tell(HvfAppWindows.notEnteredNotice) }
    }

    /// Virtual Machine › Show/Hide Windows Taskbar, while App Windows runs or waits. The VM keeps the choice
    /// (HvfDisplayWindowPlacement.taskbar) for its next App Windows.
    func toggleTaskbar() {
        guard let controller = session.appWindows ?? session.appWindowsPending else { return }
        let placement = HvfDisplayWindowPlacement(config: session.config)
        placement.taskbar = !controller.showsTaskbar
        controller.showTaskbar(placement.taskbar)
    }

    /// A new window for a VM last left in App Windows: the mode comes back once Guest Tools runs (the session's poll),
    /// and until then the menu offers Leave, which keeps the VM window. A window reopening in full screen stays so.
    func resumeRememberedAppWindows() {
        let placement = HvfDisplayWindowPlacement(config: session.config)
        guard placement.appWindows, !placement.fullScreen, !pictureInPicture, session.appWindows == nil,
              session.appWindowsPending == nil, let controller = makeAppWindows() else { return }
        session.appWindowsPending = controller
    }

    private func makeAppWindows() -> HvfAppWindowsController? {
        guard let makeFactory = HvfAppWindowsController.makeFactory,
              let entered = window?.screen ?? NSScreen.main else { return nil }
        // The screen the mode entered on as it is now, or the main one once that is gone.
        let number = NSDeviceDescriptionKey("NSScreenNumber")
        var display = entered.deviceDescription[number] as? NSNumber
        let screenDesktop = { @MainActor [weak session] () -> HvfAppWindowsDesktop? in
            let same = NSScreen.screens.first { display != nil && $0.deviceDescription[number] as? NSNumber == display }
            guard let session, let screen = same ?? NSScreen.main else { return nil }
            return HvfAppWindowsDesktop(visibleFrame: screen.visibleFrame, backingScale: screen.backingScaleFactor,
                                        retina: session.config.retinaResizeSetting)
        }
        guard let desktop = screenDesktop() else { return nil }
        let controller = HvfAppWindowsController(session: session, factory: makeFactory(session), desktop: desktop) {
            [weak self, weak session] shown, hid in
            guard let session else { return }
            if shown { HvfDisplayWindowController.present(session: session, title: session.displayTitle) }
            else { self?.hideForAppWindows(then: hid) }
        }
        controller.screenDesktop = screenDesktop
        // Another of the Mac's screens for the second display, else the same one.
        let secondScreen = { @MainActor in
            NSScreen.screens.first { $0.deviceDescription[number] as? NSNumber != display }
        }
        controller.secondDesktop = { [weak session] in
            guard let session, let screen = secondScreen() else { return screenDesktop() }
            return HvfAppWindowsDesktop(visibleFrame: screen.visibleFrame, backingScale: screen.backingScaleFactor,
                                        retina: session.config.retinaResizeSetting)
        }
        controller.otherDisplay = { [weak controller] point in
            if controller?.secondPlace != nil, secondScreen()?.frame.contains(point) == true { return nil } // it can stay
            guard let other = NSScreen.screens.first(where: { $0.frame.contains(point) })?.deviceDescription[number]
                    as? NSNumber, other != display else { return nil }
            return { display = other }
        }
        controller.showTaskbar(HvfDisplayWindowPlacement(config: session.config).taskbar)
        controller.onNotice = { [weak self] in self?.tell($0) }
        controller.onKeyWindow = { [weak self] in if let self { HvfVirtualMachineMenuTarget.shared.became(self) } }
        return controller
    }
}
#endif
