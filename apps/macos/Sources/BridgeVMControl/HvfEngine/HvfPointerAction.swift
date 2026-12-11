#if canImport(AppKit)
/// A pointer button or motion action; the raw value is the legacy `POINTER` verb. The VMM's HID path has
/// no middle, back or forward button, so those go only to an agent that takes them.
enum HvfPointerAction: String {
    case click, press, move, release, rightClick = "right-click", rightPress = "right-press", middlePress = "middle-press"
    case rightRelease = "right-release", middleRelease = "middle-release"
    case backPress = "back-press", backRelease = "back-release", forwardPress = "forward-press"
    case forwardRelease = "forward-release"

    /// The verb the ordered input route uses for this action.
    var orderedVerb: String { rawValue.replacingOccurrences(of: "-", with: "") }

    // The legacy HID route releases its complete button bitmap.
    var legacyVerb: String {
        switch self {
        case .rightRelease, .middleRelease, .backRelease, .forwardRelease: return "release"
        default: return rawValue
        }
    }

    var releasesButton: Bool {
        switch self {
        case .release, .rightRelease, .middleRelease, .backRelease, .forwardRelease: true
        default: false
        }
    }

    /// A press can move guest focus without changing the host first responder, so it
    /// invalidates a legacy clipboard paste still aimed at the previous target.
    var mayMoveGuestFocus: Bool {
        switch self {
        case .click, .press, .rightClick, .rightPress, .middlePress, .backPress, .forwardPress: true
        case .move, .release, .rightRelease, .middleRelease, .backRelease, .forwardRelease: false
        }
    }
}
#endif
