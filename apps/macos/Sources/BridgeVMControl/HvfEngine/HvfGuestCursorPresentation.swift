#if canImport(AppKit)
import CoreGraphics

/// Where the guest's hardware cursor shows, decided without touching AppKit so tests never move the
/// real cursor (HvfGuestCursorPresenter applies it).
struct HvfGuestCursorPresentation: Equatable {
    /// The macOS cursor takes the guest's image: the pointer is on the VM image of the key window.
    /// That is the zero-lag case: macOS draws its own cursor at the pointer on every refresh.
    var macCursor: Bool
    /// Windows hides its pointer under the Mac's: while someone types, or for a video or a game.
    var hidden = false
    /// The guest's sprite at its own position, in view points, while the host is not driving it.
    var sprite: CGRect?

    /// The macOS arrow and no sprite, exactly as without a hardware cursor.
    static let none = HvfGuestCursorPresentation(macCursor: false, sprite: nil)

    /// `keyWindow`: the window has the pointer (FBLayerView.hasPointer). `pointer` is the host pointer in view points, nil when it is outside the view. `paused`: the paused
    /// overlay and its Resume button cover the image, so the pointer keeps the Mac arrow there.
    static func decide(cursor: HvfGuestCursorState?, keyWindow: Bool, pointer: CGPoint?,
                       fit: HvfDisplayFit?, imageSize: CGSize, paused: Bool = false) -> HvfGuestCursorPresentation {
        guard let cursor, cursor.shapeThisBoot, let fit else { return .none }
        if keyWindow, !paused, let pointer, fit.shows(pointer) {
            // viogpudo also hides a sprite whose top left is off the screen, or parked at (0, 0): an I-beam or a
            // resize arrow near the top or left edge. There the pointer keeps the shape it had.
            let left = Int((pointer.x - fit.rect.minX) / fit.scale) - cursor.hotX
            let top = Int((pointer.y - fit.rect.minY) / fit.scale) - cursor.hotY
            let shows = cursor.visible || left < 0 || top < 0 || (left == 0 && top == 0)
            // Otherwise the macOS arrow: Windows may be drawing the pointer itself.
            return HvfGuestCursorPresentation(macCursor: shows, hidden: !shows, sprite: nil)
        }
        guard cursor.visible else { return .none }
        // The guest position is the sprite's top left (virtio-gpu's cursor position: WDDM's pointer
        // position, which can be negative); the pointer itself is at the hot spot.
        let x = CGFloat(cursor.x), y = CGFloat(cursor.y)
        let pointerX = x + CGFloat(cursor.hotX), pointerY = y + CGFloat(cursor.hotY)
        guard pointerX >= 0, pointerY >= 0, pointerX <= imageSize.width, pointerY <= imageSize.height else {
            return .none
        }
        let origin = CGPoint(x: fit.rect.minX + x * fit.scale, y: fit.rect.minY + y * fit.scale)
        let size = CGSize(width: CGFloat(cursor.width) * fit.scale, height: CGFloat(cursor.height) * fit.scale)
        return HvfGuestCursorPresentation(macCursor: false, sprite: CGRect(origin: origin, size: size))
    }
}

extension HvfConnectionState {
    /// The helper is running, so display.cursor is this boot's: hidden or shown by the guest. While
    /// stopping, only during a Stop that waits for Windows, which still draws its pointer.
    func guestCursorIsLive(stopWaitsForWindows: Bool) -> Bool {
        switch self {
        case .booting, .connected: return true
        case .stopping: return stopWaitsForWindows
        case .stopped, .timedOut: return false
        }
    }
}

extension HvfEngineSession {
    var guestCursorIsLive: Bool { connectionState.guestCursorIsLive(stopWaitsForWindows: stopWaitsForWindows) }
}
#endif
