#if canImport(AppKit)
import AppKit
import IOSurface
import QuartzCore

/// One session's guest frames for every view that shows them: the VM window's and each app window's crop of it
/// (FBLayerView.crop). It maps display.fb, copies each new frame once into its IOSurfaces, asks the writer for frames, and gives every subscribed view the same contents. The display tick of one view whose link runs, the `driver`, does that work; another
/// view's tick only sends its own pointer and updates its cursor. With every view's window covered no link runs
/// and nothing is read, as with the one VM window.
@MainActor
final class HvfFramebufferFrameSource {
    private weak var session: HvfEngineSession?
    var framebufferMapping: HvfFramebufferMapping?
    var lastProcessedSeq: UInt64 = .max
    var freshFrameWait = HvfFramebufferFreshFrameWait()
    var frameReader = HvfFramebufferFrameReader()
    /// Where frames are copied and shown from.
    var surfaces = HvfFramebufferSurfaces()
    var frameRequester = HvfFramebufferFrameRequester()
    private var lastDisplayPauseGeneration: UInt64 = 0
    /// What the views show, and its size in guest pixels.
    private var frame: (contents: IOSurfaceRef, size: CGSize)?
    private let views = NSHashTable<FBLayerView>.weakObjects()
    /// The VM window's own view, not an app window's.
    var vmView: FBLayerView? { views.allObjects.first { $0.crop == nil } }
    /// The view whose display tick reads frames.
    private(set) weak var driver: FBLayerView?
    private typealias DisplayFiles = (evidenceDir: String, framebuffer: String, cursor: String)
    private var cachedDisplayFiles: DisplayFiles?

    private let display: HvfGuestDisplay

    /// The view that shows the whole display, not an app window's part of it.
    var wholeView: FBLayerView? { views.allObjects.first { $0.crop == nil && $0.window != nil } }

    init(session: HvfEngineSession, display: HvfGuestDisplay = .first) {
        self.session = session
        self.display = display
    }

    /// `view` shows this source's frames from now on, the current one at once.
    func subscribe(_ view: FBLayerView) {
        guard !views.contains(view) else { return }
        views.add(view)
        if let frame { view.show(frame.contents, guestSize: frame.size) }
        else { view.invalidateDisplay(waitingForFirstFrame: true) }
    }

    func resumeDisplayLinks() {
        for view in views.allObjects { view.displayVisibilityChanged() }
    }

    /// A replacement helper starts with a fresh mouse. A pause keeps releases the HID mouse still needs.
    func discardPointerInput(keeping buttons: Int = 0) {
        for view in views.allObjects { view.discardPointerInput(keeping: buttons) }
    }

    /// The last view to go lets the mapping and the surfaces go.
    func unsubscribe(_ view: FBLayerView) {
        views.remove(view)
        if driver === view { driver = nil }
        let remaining = views.allObjects
        // A detached VM view no longer owns the size. A replacement (even hidden) or
        // App Windows still does; closing one of its crops never changes the desktop.
        if display == .first, view.crop == nil, let session, session.appWindows == nil, !remaining.contains(where: { $0.crop == nil }) {
            session.displayResize.viewClosed()
        }
        guard remaining.isEmpty else { return }
        resetMapping()
        surfaces.reset()
        frame = nil
    }

    /// `view`'s display tick (FBLayerView.refreshFrame). It reads, asks for and shows frames when `view` drives:
    /// no other view's link runs. Otherwise it does nothing, and the driver's ticks bring `view` its frames.
    func refresh(for view: FBLayerView, at timestamp: TimeInterval, target: TimeInterval) -> HvfDisplayTick {
        subscribe(view)
        if let driver, driver !== view, driver.displayLinkRuns { return .repeated }
        driver = view
        // The probe reports a full disk before it finishes parking the guest.
        let canRequestFrame = session?.pause.holdsInput != true && session?.diskFullPath == nil
        // A retained frame can still be shown, but it doesn't tell us the guest is drawing again.
        let pauseGeneration = session?.displayPauseGeneration ?? 0
        if !canRequestFrame || pauseGeneration != lastDisplayPauseGeneration { resetFrameRequests() }
        lastDisplayPauseGeneration = pauseGeneration

        guard ensureMapping(), var mapping = framebufferMapping else {
            freshFrameWait.reset()
            invalidate()
            return .unmapped
        }
        // While frames stream, ask first and show the answer on this tick (HvfFramebufferFreshFrameWait.swift).
        let askedFirst = canRequestFrame && freshFrameWait.streaming && frameRequester.answers(mapping)
        if askedFirst {
            frameRequester.post(mapping, path: framebufferPath)
            // Still request a frame if this tick is late, but don't wait for it.
            if CACurrentMediaTime() < target {
                _ = freshFrameWait.waitForNewFrame(mapping.pointer, shown: lastProcessedSeq)
            }
        }
        var presented = false
        defer {
            if canRequestFrame {
                freshFrameWait.noteTick(presented: presented)
                if !askedFirst, framebufferMapping === mapping { frameRequester.post(mapping, path: framebufferPath) }
            }
        }
        var (read, contents) = readFrame(mapping)
        // Even the frame we just asked for can be larger than the mapping. Retry once on the
        // same backing before treating the display as lost and cancelling input in every view.
        if case .invalid = read, let path = framebufferPath,
           let grown = HvfFramebufferMapping(path: path, growing: mapping) {
            resetMapping()
            framebufferMapping = grown
            mapping = grown
            (read, contents) = readFrame(mapping)
        }
        guard case let .frame(width, height, sequence, published) = read else {
            if case .invalid = read {
                resetMapping(); invalidate()
            }
            return HvfDisplayTick(unpresented: read)
        }
        guard let contents else {
            return .busy
        }

        let previous = lastProcessedSeq
        lastProcessedSeq = sequence
        presented = true
        publish(contents, size: CGSize(width: CGFloat(width), height: CGFloat(height)))
        return .presented(sequence: sequence, previous: previous, published: published)
    }

    func resetFrameRequests() {
        freshFrameWait.reset()
        frameRequester.discardPending()
    }

    func ensureMapping() -> Bool {
        if let mapping = framebufferMapping {
            guard let currentLength = mapping.currentLength(matching: framebufferPath) else {
                resetMapping()
                return false
            }
            if currentLength == mapping.length { return true }
            resetMapping()
        }
        guard let framebufferPath else { return false }
        framebufferMapping = HvfFramebufferMapping(path: framebufferPath)
        return framebufferMapping != nil
    }

    func resetMapping() {
        frameRequester.reset()
        framebufferMapping = nil
        lastProcessedSeq = .max
        freshFrameWait.reset()
    }

    var framebufferPath: String? { displayFiles?.framebuffer }

    var guestCursorPath: String? { displayFiles?.cursor }

    /// Every view shows `contents`: one copy of the frame, however many windows show it.
    private func publish(_ contents: IOSurfaceRef, size: CGSize) {
        frame = (contents, size)
        for view in views.allObjects { view.show(contents, guestSize: size) }
    }

    /// The display went away: every view drops its frame and the input that needed it.
    private func invalidate() {
        frame = nil
        for view in views.allObjects { view.invalidateDisplay() }
    }

    /// Freeze the displayed pixels now, before the save panel opens. The next ticks reuse the surface.
    func screenshot() -> CGImage? {
        guard let surface = frame?.contents, lastProcessedSeq != 0, lastProcessedSeq != .max,
              IOSurfaceLock(surface, .readOnly, nil) == 0 else { return nil }
        defer { IOSurfaceUnlock(surface, .readOnly, nil) }
        let width = IOSurfaceGetWidth(surface), height = IOSurfaceGetHeight(surface)
        let stride = IOSurfaceGetBytesPerRow(surface)
        let bytes = Data(bytes: IOSurfaceGetBaseAddress(surface), count: stride * height)
        guard let provider = CGDataProvider(data: bytes as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: stride,
                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: [.byteOrder32Little,
                           CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue)],
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// Reads the newest frame into one of the display's IOSurfaces.
    private func readFrame(_ mapping: HvfFramebufferMapping) -> (HvfFramebufferFrameReader.Outcome, IOSurfaceRef?) {
        func read() -> HvfFramebufferFrameReader.Outcome {
            frameReader.read(mapping.pointer, length: mapping.length, shown: lastProcessedSeq, into: &surfaces)
        }
        var outcome = read()
        // The stopped display link has no next tick to wait for a free surface: take the retained frame in a new one.
        if case .destinationBusy = outcome, session?.connectionState == .stopped {
            surfaces.reset()
            outcome = read()
        }
        return (outcome, surfaces.present())
    }

    /// The display files of the session's evidence folder, made again only when that folder changes (a start or
    /// a settings save can give the same session another one), not on every display tick.
    private var displayFiles: DisplayFiles? {
        guard let evidenceDir = session?.config.evidenceDir else { return nil }
        if cachedDisplayFiles?.evidenceDir != evidenceDir {
            let framebuffer = evidenceDir + "/" + display.framebuffer
            cachedDisplayFiles = (evidenceDir, framebuffer, evidenceDir + "/" + display.cursor)
        }
        return cachedDisplayFiles
    }
}
#endif
