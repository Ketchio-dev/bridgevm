#if canImport(AppKit)
import AppKit
import SwiftUI
import QuartzCore
import Darwin

struct HvfFramebufferView: NSViewRepresentable {
    @ObservedObject var session: HvfEngineSession

    func makeNSView(context: Context) -> FBLayerView {
        FBLayerView(session: session)
    }

    func updateNSView(_ nsView: FBLayerView, context: Context) { nsView.updateSession(session) }

    static func dismantleNSView(_ nsView: FBLayerView, coordinator: ()) {
        nsView.teardown(whileSwiftUITearsDown: true)
    }
}

final class FBLayerView: HvfFramebufferTextInput {
    private(set) weak var session: HvfEngineSession?
    /// The session's frames, shared with its other display views (HvfFramebufferFrameSource.swift).
    private(set) var frameSource: HvfFramebufferFrameSource
    /// Which of Windows' displays this view shows.
    private(set) var display: HvfGuestDisplay
    /// An app window Windows moved to its other display.
    func show(display next: HvfGuestDisplay) {
        guard next != display, let session else { return }
        frameSource.unsubscribe(self)
        display = next
        frameSource = next == .first ? session.frameSource : session.secondDisplay.frameSource
        pointerMoves.reset()
        guestCursor.reset()
        frameSource.subscribe(self)
    }
    /// The VM window's view: the session's input goes with it. An app window's or the second display's only joins it.
    private var isMain: Bool { crop == nil && display == .first }
    /// The part of the guest image this view shows, in guest pixels: an app window's crop. nil shows the whole
    /// image, as the VM window does; only such a view asks the guest for its size.
    var crop: CGRect? {
        didSet {
            guard crop != oldValue else { return }
            placeContents()
            describeShownSize()
            if (crop == nil) != (oldValue == nil) { updateTrackingAreas() }
        }
    }
    /// The part of `crop` Windows draws, in guest pixels: an app window's visible frame. The rest of the crop, the
    /// invisible border Windows resizes the window from, is masked out (see-through) but still takes the pointer, so
    /// Windows hit-tests it, shows its resize cursor there and resizes the window. nil shows the whole crop.
    var visibleFrame: CGRect? {
        didSet { if visibleFrame != oldValue { placeContents(); describeShownSize() } }
    }
    /// Keeps `visibleFrame` opaque, and nothing else.
    private let visibleMask: CALayer = {
        let mask = CALayer()
        mask.backgroundColor = NSColor.black.cgColor
        return mask
    }()
    private var guestSize: CGSize = .zero {
        didSet {
            if guestSize != oldValue { describeShownSize() }
            if hasGuestSize, display == .first, let session, !session.displayShowedFrame { session.displayShowedFrame = true }
        }
    }
    /// VoiceOver's value: the size of what the view shows once Windows shows a picture, the guest image or an app
    /// window's part of it (its visible frame, else its crop), not the whole Windows desktop behind an app window.
    private func describeShownSize() {
        let shown = guestSize.width > 0 && guestSize.height > 0 ? (visibleFrame ?? crop)?.size ?? guestSize : .zero
        HvfDisplaySurfaceAccessibility.update(self, shownSize: shown, linux: session?.isLinuxGuest == true)
    }
    private var pointerMoves = HvfPointerMoveMailbox()
    private let pointerCapture = HvfPointerCapture()
    private let inputFocusMonitor = HvfInputFocusMonitor()
    /// The guest's hardware cursor (HvfGuestCursorPresenter.swift).
    let guestCursor = HvfGuestCursorPresenter()
    /// Whether this view's window is the key window, and where the pointer is in the view; tests set them.
    lazy var windowIsKey: () -> Bool = { [weak self] in self?.window?.isKeyWindow == true }
    var appIsActive: () -> Bool = { NSApplication.shared.isActive }
    lazy var hostPointer: () -> CGPoint? = { [weak self] in
        guard let self, let window = self.window else { return nil }
        return self.convert(window.mouseLocationOutsideOfEventStream, from: nil)
    }
    var frameDisplayLink: CADisplayLink?
    var repeatedSince: TimeInterval?
    var resting: HvfFrameWait?
    var inputFrame: HvfFrameWait?
    private var windowSharingObservation: NSKeyValueObservation?
    private var pointerTrackingArea: NSTrackingArea?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    /// An app window's first click reaches Windows too, as a click on a Mac app's inactive window does.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { crop != nil || session?.config.usesSecondDisplay == true }
    override var keepsWindowCycling: Bool { crop != nil }
    private var pointerPresses = 0
    private var lastPress = CGPoint.zero
    // A drag out of Windows (HvfDragOut.swift): asked once per press, with the press's latest event.
    var dragOutTried = false
    var dragOutEvent: NSEvent?
    /// Changes when the left button goes down or up: a late answer belongs to the press that asked.
    var dragOutPress = 0
    /// Tests replace it so that no drag starts on the Mac.
    lazy var beginMacDrag: ([NSDraggingItem], NSEvent) -> Void = { [unowned self] in beginDraggingSession(with: $0, event: $1, source: self) }
    /// Whose display a drag is over (HvfSecondDisplay.otherDisplay).
    private weak var dragView: FBLayerView?
    /// Where a drag from an app window is while Windows has two displays (HvfAppWindowsController.pointer).
    private var dragPlace: AppWindowPointer?
    private typealias AppWindowPointer = (display: HvfGuestDisplay, pixel: CGPoint, size: CGSize)
    private func appWindowPointer(_ event: NSEvent) -> AppWindowPointer? {
        guard crop != nil, pointerCapture.isArmed(button: event.buttonNumber), let window else { return nil }
        return session?.appWindows?.pointer(at: window.convertPoint(toScreen: event.locationInWindow), from: display)
    }
    var draggedOut: HvfDragOutOffer?
    var mouseButtonHeld: () -> Bool = { NSEvent.pressedMouseButtons & 1 == 1 }
    /// HvfMouseCapture.hold; tests replace it so they never touch the Mac's pointer.
    var holdMacPointer: (CGPoint?) -> Void = { HvfMouseCapture.hold(at: $0) }
    /// Losing focus releases the guest button even if the Mac button is still down.
    var canDragOut: Bool { pointerCapture.isArmed(button: 0) }
    func releaseForDragOut() { pointerCapture.cancel() }
    /// The window at a point of the screen; tests set it.
    var windowNumberAt: (NSPoint) -> Int = { NSWindow.windowNumber(at: $0, belowWindowWithWindowNumber: 0) }

    func updateSession(_ next: HvfEngineSession) {
        synchronizeTextInputTarget()
        defer { refreshAllowedInputSources() }
        guard session !== next else {
            if window != nil, next.connectionState != .stopped { startDisplayLink() }
            return
        }
        teardown()
        session = next
        frameSource = display == .first ? next.frameSource : next.secondDisplay.frameSource
        frameSource.subscribe(self)
        inputFocusMonitor.watch(window: window) { [weak self] in self?.windowResignedKey() }
        if window != nil { startDisplayLink() }
        reportDisplaySize(settled: false)
    }

    /// An app window's view passes its `crop`; the VM window's passes none.
    init(session: HvfEngineSession, crop: CGRect? = nil, display: HvfGuestDisplay = .first) {
        self.session = session
        self.display = display
        self.frameSource = display == .first ? session.frameSource : session.secondDisplay.frameSource
        self.crop = crop
        super.init(frame: .zero)

        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.contentsGravity = .resizeAspect
        HvfDisplaySurfaceAccessibility.configure(self, linux: session.isLinuxGuest)
        registerForDraggedTypes([.fileURL])
        frameSource.subscribe(self)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        releaseGamepad()
        pointerCapture.cancel()
        cancelGuestInputTarget()
        inputFocusMonitor.watch(window: window) { [weak self] in self?.windowResignedKey() }
        pointerMoves.reset()
        guestCursor.reset()

        stopDisplayLink()
        if window != nil { startDisplayLink() }
        reportDisplaySize(settled: false)
        // Typing into a just-opened VM window (at the Windows sign-in screen, say) reaches Windows without a
        // click first, unless something else in the window already has the keyboard.
        if let window, window.firstResponder === window || window.firstResponder === window.contentView {
            window.makeFirstResponder(self)
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        reportDisplaySize(settled: false)
        placeContents()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        reportDisplaySize(settled: true)
    }

    /// Moving to a screen with another scale asks for a new size when the request is in backing pixels.
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        reportDisplaySize(settled: false)
        placeContents()
    }

    /// The guest display follows the window (HvfDisplayResizeRequest): its points, or with Retina
    /// resolution its backing pixels. SwiftUI lays this view out at its minimum size before the window is
    /// shown, so only a view on screen reports.
    private func reportDisplaySize(settled: Bool) {
        guard crop == nil, let session, let window, window.isVisible else { return }
        if display == .second { return session.secondDisplay.viewResized(to: bounds.size, scale: window.backingScaleFactor, settled: settled) }
        if (window.windowController as? HvfDisplayWindowController)?.state.pictureInPicture == true { return }
        session.displayViewResized(to: bounds.size, scale: window.backingScaleFactor, settled: settled)
    }

    /// A frame of exactly the view's backing size is shown 1:1, one guest pixel per screen pixel;
    /// any other, for example while the guest switches modes, is scaled to fit.
    static func contentsGravity(frame: CGSize, view: CGSize, scale: CGFloat) -> CALayerContentsGravity {
        let backing = CGSize(width: (view.width * scale).rounded(), height: (view.height * scale).rounded())
        return frame.width > 0 && frame.height > 0 && frame == backing ? .center : .resizeAspect
    }

    /// A frame the screen shows at a whole multiple of its size, as a desktop in points is on a Retina
    /// screen, gets each pixel repeated: smoothing it (the layer's default) made Windows' text soft.
    static func magnificationFilter(frame: CGSize, view: CGSize, scale: CGFloat) -> CALayerContentsFilter {
        let backing = CGSize(width: (view.width * scale).rounded(), height: (view.height * scale).rounded())
        guard frame.width > 0, frame.height > 0 else { return .linear }
        let factor = backing.width / frame.width
        let whole = factor >= 2 && factor == factor.rounded() && backing.height == frame.height * factor
        return whole ? .nearest : .linear
    }

    /// Where `visibleFrame` shows in this view, in view points; all of it without one.
    var visibleBounds: CGRect { Self.visibleRect(visibleFrame, crop: crop, viewSize: bounds.size) ?? bounds }

    /// A crop is placed as a whole frame of its size would be.
    private func placeContents() {
        guard let layer else { return }
        let scale = window?.backingScaleFactor ?? 1
        let shown = crop?.size ?? guestSize
        let gravity = Self.contentsGravity(frame: shown, view: bounds.size, scale: scale)
        if gravity == .center, layer.contentsScale != scale { layer.contentsScale = scale }
        if layer.contentsGravity != gravity { layer.contentsGravity = gravity }
        let filter = Self.magnificationFilter(frame: shown, view: bounds.size, scale: scale)
        if layer.magnificationFilter != filter { layer.magnificationFilter = filter }
        let part = Self.contentsRect(crop: crop, imageSize: guestSize)
        if layer.contentsRect != part { layer.contentsRect = part }
        if let visible = Self.visibleRect(visibleFrame, crop: crop, viewSize: bounds.size) {
            CATransaction.begin()
            CATransaction.setDisableActions(true) // a standalone layer would animate the change
            if visibleMask.frame != visible { visibleMask.frame = visible }
            if layer.mask !== visibleMask { layer.mask = visibleMask }
            CATransaction.commit()
        } else if layer.mask != nil {
            layer.mask = nil
        }
    }

    /// Where `visible` (guest pixels, inside `crop`) lies in a view of `viewSize` showing `crop`, in view points: the
    /// crop is fitted and centred as HvfDisplayFit places it, and a flipped view's layer and its mask run down from the
    /// top. nil when it is all of the crop.
    static func visibleRect(_ visible: CGRect?, crop: CGRect?, viewSize: CGSize) -> CGRect? {
        guard let visible, let crop, visible != crop, crop.width > 0, crop.height > 0 else { return nil }
        let scale = min(viewSize.width / crop.width, viewSize.height / crop.height)
        let left = (viewSize.width - crop.width * scale) / 2, top = (viewSize.height - crop.height * scale) / 2
        return CGRect(x: left + (visible.minX - crop.minX) * scale, y: top + (visible.minY - crop.minY) * scale,
                      width: visible.width * scale, height: visible.height * scale)
    }

    /// The part of the frame `crop` shows, in the layer's unit coordinates: AppKit flips a flipped view's layer,
    /// so y runs down from the frame's top as guest pixels do. The whole frame without a crop or a frame.
    static func contentsRect(crop: CGRect?, imageSize: CGSize) -> CGRect {
        guard let crop, imageSize.width > 0, imageSize.height > 0 else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        return CGRect(x: crop.minX / imageSize.width, y: crop.minY / imageSize.height,
                      width: crop.width / imageSize.width, height: crop.height / imageSize.height)
    }

    /// An app window's view (`crop`) follows the pointer while its window is not key too, for the guest's hover.
    override func updateTrackingAreas() {
        if let pointerTrackingArea {
            removeTrackingArea(pointerTrackingArea)
        }

        // With two displays the pointer hovers over the one whose window is not key too.
        let active: NSTrackingArea.Options = crop != nil ? .activeAlways
            : session?.config.usesSecondDisplay == true ? .activeInActiveApp : .activeInKeyWindow
        let trackingArea = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, active, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        pointerTrackingArea = trackingArea
        addTrackingArea(trackingArea)

        super.updateTrackingAreas()
    }

    /// What the tick did, for the session's `app display pacing:` record (HvfFramebufferDisplayTick.swift). The
    /// session's frame source reads and shows the frame (HvfFramebufferFrameSource.refresh).
    @discardableResult func refreshFrame(at timestamp: TimeInterval, target: TimeInterval = .infinity) -> HvfDisplayTick {
        synchronizeTextInputTarget()
        if session?.mouseCaptureUnavailable != nil { releaseMouse() }
        defer {
            flushPendingPointerMove()
            updateGuestCursor(pointer: hostPointer(), reload: true)
        }
        return frameSource.refresh(for: self, at: timestamp, target: target)
    }

    /// A frame of the session's frame source: the same IOSurface in each of its views.
    func show(_ contents: Any, guestSize size: CGSize) {
        layer?.contents = contents
        guestSize = size
        placeContents()
    }

    /// `whileSwiftUITearsDown`: called from dismantleNSView. Cancelling the input target polls the session,
    /// which publishes changes, and SwiftUI on macOS 15 aborts on a change during its own teardown ("Fatal
    /// access conflict detected", seen on the CI runner with the stop-wait strip): the cancel waits one turn.
    func teardown(whileSwiftUITearsDown: Bool = false) {
        releaseGamepad()
        releaseMouse(later: whileSwiftUITearsDown)
        giveBackInputSource()
        if whileSwiftUITearsDown {
            DispatchQueue.main.async { [pointerCapture] in pointerCapture.cancel() }
            cancelModifierTap()
            cancelTextComposition()
            if isMain {
                DispatchQueue.main.async { [weak session] in
                    guard session?.mouseCaptureOwner == nil else { return }
                    session?.cancelOrderedInputTarget()
                }
            }
        } else {
            pointerCapture.cancel()
            cancelGuestInputTarget()
        }
        inputFocusMonitor.stop()
        stopDisplayLink()
        frameSource.unsubscribe(self)
        pointerMoves.reset()
        guestCursor.reset()
        guestSize = .zero
        layer?.contents = nil
    }

    override func mouseMoved(with event: NSEvent) {
        wakeForInput()
        if looked(event) { return }
        updateGuestCursor(pointer: point(event))
        guard hasGuestSize else { return }
        pointerMoves.offer(point(event))
    }

    /// Adds a captured mouse's movement to what the next display tick sends.
    private func looked(_ event: NSEvent) -> Bool {
        guard crop == nil, let session, session.mouseCaptured else { return false }
        session.mouseLook.dx += event.deltaX
        session.mouseLook.dy += event.deltaY
        session.flushMouseLook() // at once; behind a move still going in, it joins the one that waits
        return true
    }

    override func mouseEntered(with event: NSEvent) {
        updateGuestCursor(pointer: point(event))
    }

    /// Leaving the view: the arrow again, and the guest's sprite at its own position.
    override func mouseExited(with event: NSEvent) {
        updateGuestCursor(pointer: nil)
    }

    override func mouseDragged(with event: NSEvent) {
        wakeForInput()
        cancelModifierTap() // a modifier pressed during a drag modifies the drop, as during a click
        if looked(event) { return }
        updateGuestCursor(pointer: point(event))
        guard hasGuestSize else { return }
        if let place = appWindowPointer(event) {
            dragPlace = place
            pointerMoves.offer(place.pixel)
            pointerCapture.updateRelease(release(at: place, button: event.buttonNumber), button: event.buttonNumber)
            return dragOutIfOutside(event)
        }
        let (view, location) = held(event, button: event.buttonNumber)
        if view !== dragView { dragView?.pointerMoves.reset() } // no older move on the display it left
        dragView = view
        view.pointerMoves.offer(location)
        if let release = view.pointerRelease(at: location, button: event.buttonNumber) {
            pointerCapture.updateRelease(release, button: event.buttonNumber)
        }
        dragOutIfOutside(event)
    }

    override func rightMouseDragged(with event: NSEvent) { mouseDragged(with: event) }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        releaseGuestInputForFocusLoss()
        return true
    }

    override func mouseDown(with event: NSEvent) {
        cancelModifierTap()
        settleCompositionForClick()
        window?.makeFirstResponder(self)
        pointerMoves.reset()
        dragOutTried = false
        dragOutPress += 1

        guard let session, hasGuestSize else {
            return notePress(session == nil ? "no-session" : "no-guest-size")
        }

        // Windows takes a second press for a double-click only within 2 pixels of the first; macOS allows more.
        var location = point(event)
        if event.clickCount > 1, hypot(location.x - lastPress.x, location.y - lastPress.y) < 8 { location = lastPress }
        lastPress = location
        let outcome = session.sendPointerPress(
            location: location,
            viewSize: bounds.size,
            imageSize: guestSize,
            crop: crop, display: display,
            modifiers: guestModifiers(event)
        )
        notePress(outcome)
        armRelease(after: outcome, at: location, button: 0)
    }

    /// Only a press that went to a route (HvfEngineSession.pressAdmitted) arms its button's release. A refused one
    /// (a full queue behind a request in flight) arms nothing, so its mouse-up sends no lone release to Windows.
    private func armRelease(after outcome: String, at location: CGPoint, button: Int) {
        guard HvfEngineSession.pressAdmitted(outcome), let release = pointerRelease(at: location, button: button) else { return }
        pointerCapture.arm(button: button, release: release)
        awaitInputFrame()
    }

    private func notePress(_ outcome: String) {
        pointerPresses += 1
        HvfDisplaySurfaceAccessibility.notePress(self, count: pointerPresses, outcome: outcome)
    }

    override func mouseUp(with event: NSEvent) {
        dragOutPress += 1
        releasePointer(with: event, button: 0)
    }

    private func releasePointer(with event: NSEvent, button: Int) {
        cancelModifierTap()
        pointerMoves.reset()
        // Nothing armed: its press was refused or never sent, or a focus loss already released it.
        guard pointerCapture.isArmed(button: button) else { return }
        // Mouse-up may be back here before the last drag on the other display was sampled.
        dragView?.pointerMoves.reset()
        dragView = nil
        guard hasGuestSize else { return pointerCapture.cancel() }
        if let place = appWindowPointer(event) {
            pointerCapture.disarm(button: button)
            dragPlace = nil
            session?.sendPointerRelease(location: place.pixel, viewSize: place.size, imageSize: place.size,
                                        display: place.display, modifiers: guestModifiers(event), button: button)
            return
        }
        let (view, location) = held(event, button: button)
        if let release = view.pointerRelease(at: location, modifiers: guestModifiers(event), button: button) {
            pointerCapture.disarm(button: button)
            release()
        } else {
            pointerCapture.cancel()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        cancelModifierTap()
        settleCompositionForClick()
        window?.makeFirstResponder(self)
        pointerMoves.reset()

        guard let session, hasGuestSize else {
            return
        }

        let outcome = session.sendPointerRightPress(
            location: point(event),
            viewSize: bounds.size,
            imageSize: guestSize,
            crop: crop, display: display,
            modifiers: guestModifiers(event)
        )
        armRelease(after: outcome, at: point(event), button: 1)
    }

    override func rightMouseUp(with event: NSEvent) {
        releasePointer(with: event, button: 1)
    }

    /// The middle button (2) reaches an agent that takes it, and so do a mouse's back (3) and forward (4) buttons;
    /// other buttons, and every button without such an agent, stay with the Mac.
    override func otherMouseDown(with event: NSEvent) {
        cancelModifierTap()
        guard guestTakes(event), let session, hasGuestSize else { return super.otherMouseDown(with: event) }
        settleCompositionForClick()
        window?.makeFirstResponder(self)
        pointerMoves.reset()
        let button = event.buttonNumber, location = point(event), modifiers = guestModifiers(event)
        let outcome = button == 2
            ? session.sendPointerMiddlePress(location: location, viewSize: bounds.size, imageSize: guestSize,
                                             crop: crop, display: display, modifiers: modifiers)
            : session.sendPointerXPress(button: button, location: location, viewSize: bounds.size,
                                        imageSize: guestSize, crop: crop, display: display, modifiers: modifiers)
        armRelease(after: outcome, at: location, button: button)
    }

    override func otherMouseUp(with event: NSEvent) {
        guard guestTakes(event) else {
            pointerCapture.disarm(button: event.buttonNumber)
            return super.otherMouseUp(with: event)
        }
        releasePointer(with: event, button: event.buttonNumber)
    }

    override func otherMouseDragged(with event: NSEvent) {
        guard guestTakes(event) else { return super.otherMouseDragged(with: event) }
        mouseDragged(with: event)
    }

    private func guestTakes(_ event: NSEvent) -> Bool {
        switch event.buttonNumber {
        case 2: session?.guestMiddleButton == true
        case 3, 4: session?.guestXButtons == true
        default: false
        }
    }

    /// The guest modifiers held for a button or scroll event, mapped as keys are (HvfHostKeyMapping.pointerModifiers).
    /// Each request carries its own and the guest releases them with it; moves, a drag's included, carry none.
    private func guestModifiers(_ event: NSEvent) -> String {
        session?.keyMapping.pointerModifiers(event.modifierFlags) ?? ""
    }

    /// The guest modifiers of the scroll under the fingers; its momentum keeps them, whatever is pressed meanwhile.
    private var scrollModifiers = ""

    override func scrollWheel(with event: NSEvent) {
        cancelModifierTap()
        if event.momentumPhase.isEmpty { scrollModifiers = guestModifiers(event) }
        guard let session, hasGuestSize,
              session.sendPointerScroll(HvfScrollAccumulator.Delta(event), location: point(event),
                                        viewSize: bounds.size, imageSize: guestSize, crop: crop, display: display,
                                        modifiers: scrollModifiers) else { return }
        // The scroll moved the guest pointer to its own position; an older coalesced move must not follow.
        pointerMoves.reset()
    }

    /// AppKit's discrete page swipe, not horizontal scrolling in a document. The guest gets the
    /// same Back or Forward click as a mouse at this point, including on a second display.
    override func swipe(with event: NSEvent) {
        guard event.deltaX != 0, event.deltaY == 0, let session, hasGuestSize, session.guestXButtons,
              !session.mouseCaptured, !session.pause.holdsInput, !pointerCapture.hasPress else {
            return super.swipe(with: event)
        }
        let button = event.deltaX > 0 ? 3 : 4
        let location = point(event), modifiers = guestModifiers(event)
        guard let release = pointerRelease(at: location, modifiers: modifiers, button: button) else { return }
        cancelModifierTap()
        settleCompositionForClick()
        pointerMoves.reset()
        let outcome = session.sendPointerXPress(button: button, location: location, viewSize: bounds.size,
            imageSize: guestSize, crop: crop, display: display, modifiers: modifiers)
        if HvfEngineSession.pressAdmitted(outcome) { release() }
    }

    /// The part of a wheel notch the current pinch has not sent yet.
    private var pinchNotches = 0.0

    /// A pinch is Ctrl+wheel, which zooms in most Windows apps: one notch per 10%. Whole notches only, since some
    /// apps zoom a step for any wheel event. An agent that can't hold Ctrl gets nothing: it would scroll the page.
    override func magnify(with event: NSEvent) {
        cancelModifierTap()
        if event.phase.contains(.began) { pinchNotches = 0 }
        guard let session, hasGuestSize, !session.mouseCaptured, !session.pause.holdsInput,
              session.inputDriver.router.takes(.pointerModifiers) else { pinchNotches = 0; return }
        pinchNotches += event.magnification * 10
        let notches = pinchNotches.rounded(.towardZero)
        guard notches != 0 else { return }
        pinchNotches -= notches
        // `beginsGesture`: a fraction an earlier Ctrl+scroll left over is not part of the pinch.
        guard session.sendPointerScroll(.init(x: 0, y: notches, precise: false, beginsGesture: true), location: point(event),
                                        viewSize: bounds.size, imageSize: guestSize, crop: crop, display: display,
                                        modifiers: "c") else { return }
        pointerMoves.reset() // as after a scroll
    }

    // Finder drops: files and folders are copied to the guest Desktop, then dropped on the window at the drop's
    // point (HvfEngineSessionFileDrop.swift).
    private static let fileURLsOnly: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard session != nil,
              sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: Self.fileURLsOnly) else { return [] }
        showDropTarget(true)
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { showDropTarget(false) }

    override func draggingEnded(_ sender: NSDraggingInfo) { showDropTarget(false) }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        showDropTarget(false)
        let at = HvfDisplayCoordinates.guestPixel(location: convert(sender.draggingLocation, from: nil),
                                                  viewSize: bounds.size, imageSize: guestSize, crop: crop)
        // The agent drops at a place on the first display; from the second one, files go to the Windows desktop.
        return acceptFileDrop(from: sender.draggingPasteboard, at: display == .first ? at : nil)
    }

    /// A drop was handed to the session (its notice shows the copy): App Windows shows that notice in this view's window.
    var onFileDrop: (() -> Void)?

    func acceptFileDrop(from pasteboard: NSPasteboard, at: HvfGuestPixel? = nil) -> Bool {
        guard let session,
              let items = pasteboard.readObjects(forClasses: [NSURL.self], options: Self.fileURLsOnly) as? [URL],
              !items.isEmpty else { return false }
        let copying = session.copyDroppedFiles(items, at: at) != nil
        onFileDrop?()
        return copying
    }

    private func showDropTarget(_ shown: Bool) {
        layer?.borderWidth = shown ? 4 : 0
        layer?.borderColor = shown ? NSColor.controlAccentColor.cgColor : nil
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard crop == nil, let session, session.mouseCaptured, HvfMouseCapture.isShortcut(event) else {
            return super.performKeyEquivalent(with: event)
        }
        cancelModifierTap()
        session.captureView?.releaseMouse()
        return true
    }

    /// Command chords stay as they are, so ⌃⌘M and ⌘Tab work.
    private var holdsPhysicalKeys: Bool { crop == nil && session?.holdsPhysicalKeys == true }

    // Don't start a Mac input-method session whose first syllable could commit after Resume.
    // Keep accepting key-ups and modifier releases, including during a disk-full pause.
    override func keyDown(with event: NSEvent) {
        guard session?.pause.holdsInput != true else { return }
        // 한/영 or かな, and 한자 or 英数: Linux composes text with its own input method, which these switch.
        if session?.isLinuxGuest == true, let key = [0x68: "lang1", 0x66: "lang2"][event.keyCode] {
            if !event.isARepeat { _ = session?.sendDisplayInput(.key(key)) }
            return
        }
        guard holdsPhysicalKeys, !event.modifierFlags.contains(.command),
              let action = HvfModifierChord.physicalName(keyCode: event.keyCode) else { return super.keyDown(with: event) }
        session?.holdPhysicalKey(action, keyCode: event.keyCode)
    }

    override func flagsChanged(with event: NSEvent) {
        guard holdsPhysicalKeys else {
            // Still release held chords, but never carry a tap begun while paused into Resume.
            super.flagsChanged(with: event)
            if session?.pause.holdsInput == true { cancelModifierTap() }
            return
        }
        cancelModifierTap()
        // The Mac sends no key-up for a key released while Command is down.
        if event.modifierFlags.contains(.command) { session?.releaseHeldKeys(); return }
        let (action, flag): (String, NSEvent.ModifierFlags)
        switch event.keyCode { // kVK_Shift, kVK_Control, kVK_Option and their right-hand keys
        case 0x38, 0x3c: (action, flag) = ("shift", .shift)
        case 0x3b, 0x3e: (action, flag) = ("ctrl", .control)
        case 0x3a, 0x3d: (action, flag) = ("alt", .option)
        default: return
        }
        // Both sides share one guest modifier. The last key released can differ from the first pressed.
        if event.modifierFlags.contains(flag) {
            session?.holdPhysicalKey(action, keyCode: event.keyCode)
        } else if let held = session?.heldKeys.actions.first(where: { $0.action == action }) {
            session?.sendKeyUp(keyCode: held.keyCode)
        }
    }

    override func setMarkedText(_ value: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard session?.pause.holdsInput != true else { return }
        super.setMarkedText(value, selectedRange: selectedRange, replacementRange: replacementRange)
    }

    override var guestInputAvailable: Bool { session != nil && hasGuestSize }
    override var guestInputIdentity: HvfTextInputTargetIdentity? { session?.textInputTarget }
    override func sendGuestKeyEvent(_ event: NSEvent) -> Bool {
        guard let session, HvfFramebufferKeyInput.send(event, to: session) else { return false }
        if event.type == .keyDown, !event.isARepeat { awaitInputFrame() }
        return true
    }
    override func sendGuestText(_ text: String) -> Bool {
        guard session?.sendDisplayInput(.text(text)) == true else { return false }
        awaitInputFrame()
        return true
    }
    /// The agent's caret is in guest pixels; it is mapped as the frame is shown when the answer comes.
    override func askGuestCaret(_ found: @escaping (NSRect?) -> Void) -> Bool {
        // The caret comes in the pixels of Windows' whole desktop.
        guard let origin = display == .first ? .zero : session?.secondDisplay.place?.origin else { return false }
        return session?.requestGuestCaret { [weak self] caret in
            guard let self else { return }
            found(caret.flatMap {
                HvfGuestCaret.viewRect($0.offsetBy(dx: -origin.x, dy: -origin.y), viewSize: self.bounds.size, imageSize: self.guestSize, crop: self.crop)
            })
        } ?? false
    }
    override var guestModifierChords: Bool { session?.keyMapping.modifierChords ?? false }
    override var guestTakesNonASCIIText: Bool { session?.guestTakesNonASCIIText ?? true }
    override func releaseGuestHeldKeys() { session?.releaseHeldKeys() }
    override func releaseGuestHeldKey(_ keyCode: UInt16) { session?.sendKeyUp(keyCode: keyCode) }
    override func sendGuestModifierTap(_ action: String) {
        if let session { HvfFramebufferKeyInput.sendTap(action, to: session) }
    }
    /// A click commits the syllable being composed when that text reaches the guest before the click.
    /// A clipboard paste would not: the press cancels it, so the syllable is discarded.
    private func settleCompositionForClick() {
        _ = synchronizeTextInputTarget()
        commitTextComposition { [weak session] text in session?.displayTextPrecedesPointer(text) == true }
    }

    /// Teardown, display loss and a move to another window also drop a pending modifier tap. They change the guest
    /// input target for the VM window's view only: an app window's view (`crop`) is one of several over the same
    /// Windows desktop, so its window opening or closing (a dialog, a menu) leaves input queued for the others, and a
    /// button held in another one, alone. The keys held in it go up: its window closes before it resigns key, and
    /// the key-up may find no view. The display going away reaches the VM window's view too.
    private func cancelGuestInputTarget() {
        cancelModifierTap()
        cancelTextComposition()
        releaseMouse()
        // A different display (or a replacement view) still owns the guest keys and buttons.
        guard session?.mouseCaptureOwner == nil else { return }
        if isMain { session?.cancelOrderedInputTarget() } else if windowIsKey() { session?.releaseHeldKeys() }
    }

    /// Window resign and first-responder loss: the tap is dropped, the syllable being composed is sent, a held button
    /// goes up as at a mouse-up and the held keys go up; queued input still reaches Windows
    /// (HvfEngineSession.displayLostFocus).
    private func releaseGuestInputForFocusLoss() {
        pointerMoves.reset()
        dragView = nil
        releaseGamepad()
        cancelModifierTap()
        commitTextCompositionForFocusLoss()
        releaseMouse()
        pointerCapture.cancel()
        session?.displayLostFocus()
    }

    /// The window is no longer key (another window or app): the arrow again.
    func windowResignedKey() {
        releaseGuestInputForFocusLoss()
        updateGuestCursor(pointer: nil)
    }

    /// Shows the guest's hardware cursor for the pointer at `pointer` (view points, nil outside the
    /// view); `reload` (each display tick) reads display.cursor again. Only a running VM's file counts,
    /// so a stopped VM gives the arrow back.
    func updateGuestCursor(pointer: CGPoint?, reload: Bool = false) {
        // Captured, the Mac's pointer is hidden: Windows' own shows where it is, if the app in front shows it.
        let pointer = session?.mouseCaptured == true ? nil : pointer
        if reload {
            let live = session?.guestCursorIsLive == true && hasGuestSize
            guestCursor.refresh(path: live ? frameSource.guestCursorPath : nil)
        }
        let fit = HvfDisplayFit(viewSize: bounds.size, imageSize: guestSize, crop: crop)
        var presentation = HvfGuestCursorPresentation.decide(
            cursor: guestCursor.state, keyWindow: hasPointer(pointer), pointer: pointer, fit: fit, imageSize: guestSize,
            paused: session?.pause.holdsInput == true, guestShows: session?.guestShowsPointer == true)
        // An app window is a Mac window: no second pointer stays behind in it.
        if crop != nil { presentation.sprite = nil }
        guestCursor.apply(presentation, fit: fit, in: layer)
    }

    /// Whether the Mac's pointer at `pointer` is this window's to draw: the key window's, or that of an app window or
    /// one of two displays, which Windows follows the pointer over while another is key (updateTrackingAreas).
    private func hasPointer(_ pointer: CGPoint?) -> Bool {
        if windowIsKey() { return true }
        guard crop != nil || session?.config.usesSecondDisplay == true, let pointer, bounds.contains(pointer),
              appIsActive(), let window else { return false }
        return windowNumberAt(window.convertPoint(toScreen: convert(pointer, to: nil))) == window.windowNumber
    }

    /// With a button held on the guest, a point past the image is its nearest point on the image: Windows sees the
    /// drag reach the edge (to snap a window, say) and the release lands there.
    private func whileHeld(_ location: CGPoint, button: Int) -> CGPoint {
        guard pointerCapture.isArmed(button: button),
              let fit = HvfDisplayFit(viewSize: bounds.size, imageSize: guestSize, crop: crop) else { return location }
        return fit.clamped(location)
    }

    /// Where a drag is: on the VM's other display when the pointer is over its window, else here (`whileHeld`).
    private func held(_ event: NSEvent, button: Int) -> (view: FBLayerView, location: CGPoint) {
        if pointerCapture.isArmed(button: button), let other = otherDisplay(at: event), other.view.hasGuestSize {
            return (other.view, other.place)
        }
        return (self, whileHeld(point(event), button: button))
    }

    /// `modifiers` are those held at the button's release; a release from focus loss or a drag's update has none.
    private func pointerRelease(at location: CGPoint, modifiers: String = "", button: Int = 0) -> (() -> Void)? {
        let viewSize = bounds.size, imageSize = guestSize, crop = crop, display = display
        guard let session, HvfDisplayCoordinates.absolutePointer(
            location: location, viewSize: viewSize, imageSize: imageSize, crop: crop
        ) != nil else { return nil }
        return { [weak self, weak session] in
            self?.pointerMoves.reset()
            session?.sendPointerRelease(location: location, viewSize: viewSize, imageSize: imageSize, crop: crop, display: display,
                                        modifiers: modifiers, button: button)
        }
    }

    private func release(at place: AppWindowPointer, button: Int) -> () -> Void {
        { [weak self, weak session] in
            self?.pointerMoves.reset()
            self?.dragPlace = nil
            session?.sendPointerRelease(location: place.pixel, viewSize: place.size, imageSize: place.size,
                                        display: place.display, button: button)
        }
    }

    private var hasGuestSize: Bool {
        guestSize.width > 0 && guestSize.height > 0
    }

    private func point(_ event: NSEvent) -> CGPoint {
        convert(event.locationInWindow, from: nil)
    }

    private func flushPendingPointerMove() {
        if session?.mouseCaptured == true { pointerMoves.reset(); if crop == nil { session?.flushMouseLook() } }
        guard let location = pointerMoves.take(), let session, hasGuestSize else { return }
        if let place = dragPlace {
            session.sendPointerMove(location: place.pixel, viewSize: place.size, imageSize: place.size, display: place.display)
            return
        }
        session.sendPointerMove(location: location, viewSize: bounds.size, imageSize: guestSize, crop: crop, display: display)
    }

    func discardPointerInput(keeping buttons: Int = 0) {
        pointerCapture.keepOnly(buttons: buttons)
        dragPlace = nil
        dragView = nil
        pointerMoves.reset()
    }

    /// The session's display went away (HvfFramebufferFrameSource).
    func invalidateDisplay(waitingForFirstFrame: Bool = false) {
        // The first crop on a display has no cached picture. Keep its cross-screen drag until
        // mouse-up or a real display loss, but accept no new input against the old picture.
        if !waitingForFirstFrame || dragPlace == nil { pointerCapture.cancel() }
        guard hasGuestSize else { return }
        cancelGuestInputTarget()
        pointerMoves.reset()
        guestCursor.reset()
        guestSize = .zero
        layer?.contents = nil
    }
}
#endif

#if canImport(AppKit)

extension FBLayerView {
    func startDisplayLink() {
        guard frameDisplayLink == nil, let window else { return }
        if #available(macOS 14.0, *) {
            let link = displayLink(target: self, selector: #selector(step(_:)))
            frameDisplayLink = link
            NotificationCenter.default.addObserver(self, selector: #selector(displayVisibilityChanged(_:)),
                name: NSWindow.didChangeOcclusionStateNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(wakeForInput(_:)),
                name: NSWindow.didBecomeKeyNotification, object: window)
            windowSharingObservation = window.observe(\.hasActiveWindowSharingSession) { [weak self] _, _ in
                Task { @MainActor in self?.displayVisibilityChanged() }
            }
            displayVisibilityChanged()
            link.add(to: .main, forMode: .common)
        }
    }

    @objc func wakeForInput(_ notification: Notification? = nil) {
        if resting != nil { displayVisibilityChanged() }
    }

    func guestDidResume() {
        pointerMoves.reset() // The entire pause can fit between two ticks.
        displayVisibilityChanged()
    }

    // A view display link can keep firing through a fully opaque window. Keep the last frame on
    // the layer and resume when a viewer can see it on screen or via a window-sharing session.
    @objc private func displayVisibilityChanged(_ notification: Notification? = nil) {
        guard let window else { return }
        setDisplayLinkPaused(!window.occlusionState.contains(.visible) && !window.hasActiveWindowSharingSession)
    }

    func setDisplayLinkPaused(_ paused: Bool) {
        inputFrame = nil
        resting = nil
        repeatedSince = nil
        guard let link = frameDisplayLink, link.isPaused != paused else { return }
        pointerMoves.reset()
        if paused, drivesFrames {
            frameSource.resetFrameRequests()
            if display == .first { session?.appPacing.displayWasCovered() }
        }
        if paused { releaseGamepad() }
        link.isPaused = paused
        // A hidden window reports no size (reportDisplaySize), so a screen-scale change while it was
        // minimised or hidden, as when its display was unplugged, goes out now. A size already sent is dropped.
        if !paused { reportDisplaySize(settled: true) }
    }

    func stopDisplayLink() {
        inputFrame = nil
        resting = nil
        repeatedSince = nil
        NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        windowSharingObservation = nil
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        if #available(macOS 14.0, *), let link = frameDisplayLink {
            if drivesFrames { frameSource.resetFrameRequests() }
            link.invalidate()
            frameDisplayLink = nil
        }
    }

    /// Whether this view's display link is ticking.
    var displayLinkRuns: Bool { frameDisplayLink.map { !$0.isPaused } ?? false }

    /// Whether this view's ticks read the session's frames (HvfFramebufferFrameSource.driver), or would.
    var drivesFrames: Bool { frameSource.driver.map { $0 === self } ?? true }
}
#endif
