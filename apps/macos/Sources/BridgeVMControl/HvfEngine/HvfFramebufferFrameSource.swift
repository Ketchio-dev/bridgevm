#if canImport(AppKit)
import AppKit
import QuartzCore

/// One session's guest frames for every view that shows them: the VM window's and each app window's crop of it
/// (FBLayerView.crop). It maps display.fb, copies each new frame once into its IOSurfaces (CGImages once they
/// cannot be made), asks the writer for frames, looks up the 3D scanout's IOSurface, and gives every subscribed
/// view the same contents. The display tick of one view whose link runs, the `driver`, does that work; another
/// view's tick only sends its own pointer and updates its cursor. With every view's window covered no link runs
/// and nothing is read, as with the one VM window.
@MainActor
final class HvfFramebufferFrameSource {
    private weak var session: HvfEngineSession?
    var framebufferMapping: HvfFramebufferMapping?
    var lastProcessedSeq: UInt64 = .max
    var freshFrameWait = HvfFramebufferFreshFrameWait()
    var imageFactory = HvfFramebufferImageFactory()
    var frameReader = HvfFramebufferFrameReader()
    /// Where 2D frames are copied and shown from; nil once IOSurfaces cannot be made (then CGImages).
    var surfaces: HvfFramebufferSurfaces? = HvfFramebufferSurfaces()
    var frameRequester = HvfFramebufferFrameRequester()
    private var iosurfacePresenter = HvfIOSurfacePresenter()
    private var lastDisplayPauseGeneration: UInt64 = 0
    /// What the views show: an IOSurface or a CGImage, and its size in guest pixels.
    private var frame: (contents: Any, size: CGSize)?
    private let views = NSHashTable<FBLayerView>.weakObjects()
    /// The view whose display tick reads frames.
    private(set) weak var driver: FBLayerView?
    private typealias DisplayFiles = (evidenceDir: String, framebuffer: String, cursor: String, iosurface: URL)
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
    }

    /// A replacement helper starts with a fresh mouse. Nothing in any view is held there.
    func discardPointerInput() {
        for view in views.allObjects { view.discardPointerInput() }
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
        iosurfacePresenter.reset()
        surfaces?.reset()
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
        if presentIOSurfaceIfAvailable(at: timestamp) {
            return .iosurface
        }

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
    private func publish(_ contents: Any, size: CGSize) {
        frame = (contents, size)
        for view in views.allObjects { view.show(contents, guestSize: size) }
    }

    /// The display went away: every view drops its frame and the input that needed it.
    private func invalidate() {
        frame = nil
        for view in views.allObjects { view.invalidateDisplay() }
    }

    /// Reads the newest frame into the display's IOSurfaces, or into a CGImage when unavailable.
    private func readFrame(_ mapping: HvfFramebufferMapping) -> (HvfFramebufferFrameReader.Outcome, Any?) {
        if surfaces != nil {
            let read = frameReader.read(mapping.pointer, length: mapping.length, shown: lastProcessedSeq,
                                        into: &surfaces!)
            if case .frame = read { return (read, surfaces!.present()) }
            if surfaces!.failed {
                surfaces = nil
                NSLog("BridgeVM display: no IOSurface for the frame; showing it as an image instead")
            }
            // The stopped display link has no next tick to wait for a free surface. Take the
            // retained frame as an image now, without extending a busy writer's read budget.
            guard case .destinationBusy = read, session?.connectionState == .stopped else { return (read, nil) }
            surfaces?.reset() // The image won't be part of the surfaces' damage history.
        }
        var copy = HvfFramebufferImageCopy()
        let read = frameReader.read(mapping.pointer, length: mapping.length, shown: lastProcessedSeq, into: &copy)
        guard case let .frame(width, height, _, _) = read, let buffer = copy.buffer else { return (read, nil) }
        return (read, imageFactory.make(buffer: buffer, byteCount: copy.byteCount,
                                        width: width, height: height, stride: copy.stride))
    }

    private func presentIOSurfaceIfAvailable(at now: TimeInterval) -> Bool {
        guard let iosurfaceSidecarURL,
              let presentation = iosurfacePresenter.presentation(
                from: iosurfaceSidecarURL,
                at: now
              ) else {
            return false
        }
        // Re-assign on every display tick so Core Animation composites pixels
        // updated in place, while descriptor file I/O stays paced separately.
        publish(presentation.surface, size: CGSize(width: presentation.width, height: presentation.height))
        if presentation.changed { resetMapping() }
        return true
    }

    private var iosurfaceSidecarURL: URL? { displayFiles?.iosurface }

    /// The display files of the session's evidence folder, made again only when that folder changes (a start or
    /// a settings save can give the same session another one), not on every display tick.
    private var displayFiles: DisplayFiles? {
        guard let evidenceDir = session?.config.evidenceDir else { return nil }
        if cachedDisplayFiles?.evidenceDir != evidenceDir {
            let framebuffer = evidenceDir + "/" + display.framebuffer
            cachedDisplayFiles = (evidenceDir, framebuffer, evidenceDir + "/" + display.cursor,
                                  URL(fileURLWithPath: framebuffer + ".iosurface", isDirectory: false))
        }
        return cachedDisplayFiles
    }
}
#endif
