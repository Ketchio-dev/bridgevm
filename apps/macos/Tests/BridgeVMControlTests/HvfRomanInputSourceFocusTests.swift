import AppKit
import XCTest
@testable import BridgeVMControl

/// The display keeps the Mac's input source to Roman layouts while Windows takes only ASCII (the sign-in
/// screen before the agent runs), as a Mac password field does, and like one gives it back when focus leaves.
@MainActor
final class HvfRomanInputSourceFocusTests: XCTestCase {
    func testLeavingTheDisplayGivesBackTheInputSourceItKeptToRoman() {
        let view = RomanView()
        let context = view.recording
        context.source = "com.apple.inputmethod.Korean.2SetKorean"
        view.refreshAllowedInputSources()
        XCTAssertEqual(context.allowedInputSourceLocales, [NSAllRomanInputSourcesLocaleIdentifier])
        context.source = "com.apple.keylayout.ABC" // what macOS selects while the limit holds
        XCTAssertTrue(view.resignFirstResponder())
        XCTAssertNil(context.allowedInputSourceLocales)
        XCTAssertEqual(context.source, "com.apple.inputmethod.Korean.2SetKorean")

        // Back on the display: Roman again, and the source given back again when it leaves.
        context.source = "com.apple.inputmethod.Korean.2SetKorean"
        view.refreshAllowedInputSources()
        XCTAssertEqual(context.allowedInputSourceLocales, [NSAllRomanInputSourcesLocaleIdentifier])
        context.source = "com.apple.keylayout.ABC"
        XCTAssertTrue(view.resignFirstResponder())
        XCTAssertEqual(context.source, "com.apple.inputmethod.Korean.2SetKorean")
    }

    private final class RecordingContext: NSTextInputContext {
        var source: NSTextInputSourceIdentifier?
        private var allowed: [String]?
        override var selectedKeyboardInputSource: NSTextInputSourceIdentifier? {
            get { source }
            set { source = newValue }
        }
        override var allowedInputSourceLocales: [String]? {
            get { allowed }
            set { allowed = newValue }
        }
    }

    private final class RomanView: HvfFramebufferTextInput {
        lazy var recording = RecordingContext(client: self)
        override var inputContext: NSTextInputContext? { recording }
        override var guestInputAvailable: Bool { true }
        override var guestTakesNonASCIIText: Bool { false }
    }
}
