#if canImport(AppKit)
import AppKit
import SwiftUI

extension HvfDisplayWindowState {
    /// The existing display still owns input and presentation. Its compact
    /// size stays out of both the guest resize requests and the saved frame.
    var pictureInPicture: Bool { frameBeforePictureInPicture != nil && !fullScreen }

    func enterPictureInPicture() {
        guard let window, !fullScreen, frameBeforePictureInPicture == nil, session.appWindows == nil,
              let screen = window.screen ?? NSScreen.main else { return }
        let visible = screen.visibleFrame.insetBy(dx: 16, dy: 16)
        let content = window.contentRect(forFrameRect: window.frame)
        let scale = min(1, min(480, visible.width / 3) / content.width,
                       min(320, visible.height / 3) / content.height)
        let size = NSSize(width: (content.width * scale).rounded(), height: (content.height * scale).rounded())
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        frame.origin = NSPoint(x: visible.maxX - frame.width, y: visible.minY)
        session.appWindowsPending = nil
        frameBeforePictureInPicture = window.frame
        let restore = HvfReturnToDisplay()
        restore.display = self
        restore.layoutAttribute = .right
        window.addTitlebarAccessoryViewController(restore)
        window.level = .floating
        window.setFrame(frame, display: true)
    }

    func exitPictureInPicture() {
        guard let window, let saved = frameBeforePictureInPicture else { return }
        removePictureInPictureControl()
        // If the screen has gone away, keep the title bar within reach.
        let screen = NSScreen.screens.first { $0.frame.intersects(saved) } ?? window.screen
        frameBeforePictureInPicture = nil
        window.setFrame(window.constrainFrameRect(saved, to: screen), display: true)
    }

    func removePictureInPictureControl() {
        guard let window else { return }
        window.level = .normal
        if let index = window.titlebarAccessoryViewControllers.firstIndex(where: { $0 is HvfReturnToDisplay }) {
            window.removeTitlebarAccessoryViewController(at: index)
        }
    }
}

/// Use the title bar so the button never covers a Windows control.
private final class HvfReturnToDisplay: NSTitlebarAccessoryViewController {
    weak var display: HvfDisplayWindowState?

    override func loadView() {
        let button = NSButton(frame: NSRect(x: 0, y: 0, width: 36, height: 24))
        let label = "Exit Picture in Picture"
        button.image = NSImage(systemSymbolName: "pip.exit", accessibilityDescription: label)
        button.imagePosition = .imageOnly
        button.isBordered = false
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.setAccessibilityIdentifier("bridgevm.display.exit-picture-in-picture")
        button.target = self
        button.action = #selector(restore)
        view = button
    }

    @objc private func restore() { display?.exitPictureInPicture() }
}

struct HvfPictureInPictureCommand: View {
    @ObservedObject var display: HvfDisplayWindowState
    @ObservedObject var session: HvfEngineSession

    var body: some View {
        Button(display.pictureInPicture ? "Exit Picture in Picture" : "Enter Picture in Picture") {
            if display.pictureInPicture { display.exitPictureInPicture() }
            else { display.enterPictureInPicture() }
        }
        .disabled(display.fullScreen || session.appWindows != nil || display.window == nil)
        .accessibilityIdentifier("runtime.pictureInPicture")
    }
}
#endif
