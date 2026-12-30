#if canImport(AppKit)
import AppKit
import SwiftUI

/// View > Capture Mouse, for games that turn with the mouse: the Mac pointer is hidden and held still, and Windows
/// gets how far the mouse moved, with clicks and scrolls where its own pointer is (`here`, bvagent-pointer-input.cs).
/// The keyboard then holds keys by their place, modifiers included, instead of typing text.
enum HvfMouseCapture {
    static let shortcut = KeyboardShortcut("m", modifiers: [.control, .command])

    /// ⌃⌘M, which the Mac keeps from Windows (HvfHostKeyCommand.isReservedForMac).
    static func isShortcut(_ event: NSEvent) -> Bool {
        event.modifierFlags.intersection([.command, .control, .option, .shift]) == [.control, .command]
            && HvfModifierChord.keyName(keyCode: event.keyCode,
                charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "", shift: false) == "m"
    }

    /// Holds the Mac pointer, hidden, at `point` (global display coordinates, from the top left), or lets it go for nil.
    /// At the display's middle no click can land on the menu bar or another window.
    @MainActor static func hold(at point: CGPoint?) {
        if let point { CGWarpMouseCursorPosition(point); NSCursor.hide() } else { NSCursor.unhide() }
        CGAssociateMouseAndMouseCursorPosition(point == nil ? 1 : 0)
    }
}

extension HvfEngineSession {
    /// Why the mouse cannot be captured now; a captured one is let go then.
    var mouseCaptureUnavailable: String? {
        if isLinuxGuest { return "not available for Linux" }
        guard case .connected = connectionState, serviceStarted else { return "Windows isn’t ready" }
        if pause.holdsInput { return "resume Windows first" }
        if appWindows != nil { return "leave App Windows first" }
        return inputDriver.router.takes(.relativePointer) ? nil : "needs current Guest Tools"
    }

    /// Release the display that captured the mouse, even if the key window has changed.
    var captureView: FBLayerView? {
        if mouseCaptured { return mouseCaptureOwner }
        let second = config.usesSecondDisplay ? secondDisplay.frameSource.vmView : nil
        return second?.windowIsKey() == true ? second : frameSource.vmView
    }

    var holdsPhysicalKeys: Bool { mouseCaptured && inputDriver.router.takes(.physicalKeys) }

    /// Presses a captured keyboard's key until its key-up. A repeat, a second Shift or a key over the limit does nothing:
    /// a tap instead could type.
    func holdPhysicalKey(_ action: String, keyCode: UInt16) {
        guard heldKeys.actions.count < HvfHeldKeys.maximum, !heldKeys.actions.contains(where: { $0.action == action }),
              inputDriver.router.keyHold, sendKey(HvfModifierChord.down + action) else { return }
        heldKeys.press(keyCode, action)
    }

    /// Sends the whole counts moved since the last send. What Windows cannot take yet stays in the sum.
    func flushMouseLook() {
        let limit = CGFloat(HvfPointerInputEncoding.maxRelative)
        let x = Int(max(-limit, min(limit, mouseLook.dx))), y = Int(max(-limit, min(limit, mouseLook.dy)))
        guard mouseCaptured, !pause.holdsInput, x != 0 || y != 0,
              inputDriver.route(.pointer("moveby:\(x),\(y)"), binding: inputBinding) == .queued else { return }
        mouseLook.dx -= CGFloat(x); mouseLook.dy -= CGFloat(y)
    }
}

extension FBLayerView {
    func captureMouse() {
        guard let session, !session.mouseCaptured, session.mouseCaptureUnavailable == nil, crop == nil, guestInputAvailable,
              windowIsKey(), let window, window.makeFirstResponder(self) else { return }
        commitTextComposition()
        releaseForDragOut() // a button held now goes up at its own place
        session.mouseLook = .zero
        session.mouseCaptureOwner = self
        session.mouseCaptured = true
        let middle = window.convertPoint(toScreen: convert(NSPoint(x: bounds.midX, y: bounds.midY), to: nil))
        holdMacPointer(CGPoint(x: middle.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - middle.y))
    }

    /// `later`: SwiftUI is tearing the view down and must not see the session change now, as a release's poll would.
    func releaseMouse(later: Bool = false) {
        guard let session, session.mouseCaptureOwner === self else { return }
        session.mouseCaptureOwner = nil
        holdMacPointer(nil)
        let release = { [self] in
            releaseForDragOut() // held buttons go up while they still count as captured: without a position
            session.releaseHeldKeys()
            session.mouseCaptured = false
        }
        if later { DispatchQueue.main.async(execute: release) } else { release() }
    }
}

/// The View menu's item. It says why when it is off.
struct HvfMouseCaptureCommands: Commands {
    var body: some Commands {
        CommandGroup(after: .toolbar) { HvfMouseCaptureMenuItem() }
    }
}

private struct HvfMouseCaptureMenuItem: View {
    @ObservedObject var target = HvfVirtualMachineMenuTarget.shared

    var body: some View {
        if let display = target.display {
            HvfPictureInPictureCommand(display: display, session: display.session)
            Item(session: display.session)
        } else {
            Button("Enter Picture in Picture") {}.disabled(true)
            Button("Keep Guest Resolution") {}.disabled(true)
            Button("Capture Mouse") {}.disabled(true)
        }
    }

    private struct Item: View {
        @ObservedObject var session: HvfEngineSession

        private static let modes: [HvfDisplayResizeRequest.Size] = [
            .init(width: 1280, height: 800), .init(width: 1440, height: 900),
            .init(width: 1600, height: 900), .init(width: 1920, height: 1080),
            .init(width: 2560, height: 1440), .init(width: 3840, height: 2160)
        ]

        var body: some View {
            let boot = session.guestBoot
            Toggle("Keep Guest Resolution", isOn: Binding(get: { session.keepsGuestResolution }, set: {
                session.setKeepGuestResolution($0, boot: boot)
            }))
            .disabled(!session.canKeepGuestResolution)
            .accessibilityIdentifier("runtime.keepGuestResolution")
            if !session.isLinuxGuest {
                Menu("Windows Resolution") {
                    Button("Fit to Window") { session.setKeepGuestResolution(false, boot: boot) }
                        .disabled(!session.keepsGuestResolution)
                    Divider()
                    ForEach(Self.modes, id: \.width) { mode in
                        let title = "\(mode.width) × \(mode.height)"
                        Button(title) {
                            session.requestWindowsResolution(mode, boot: boot)
                        }
                        .disabled(!session.canRequestWindowsResolution)
                    }
                }
                .disabled(!session.canKeepGuestResolution || (!session.keepsGuestResolution && !session.canRequestWindowsResolution))
                .accessibilityIdentifier("runtime.windowsResolution")
            }
            let reason = session.mouseCaptured ? nil : session.mouseCaptureUnavailable
            Button(session.mouseCaptured ? "Release Mouse" : "Capture Mouse" + (reason.map { " (\($0))" } ?? "")) {
                guard let view = session.captureView else { return }
                if session.mouseCaptured { view.releaseMouse() } else { view.captureMouse() }
            }
            .keyboardShortcut(HvfMouseCapture.shortcut)
            .disabled(reason != nil)
            .accessibilityIdentifier("runtime.captureMouse")
        }
    }
}

/// Shown over the VM window's display for as long as it has the mouse. HvfSecondDisplay shows the text over its own.
struct HvfMouseCaptureNotice: View {
    @ObservedObject var session: HvfEngineSession

    var body: some View {
        // The owner is set before `mouseCaptured` is published (captureMouse).
        if session.mouseCaptured, session.mouseCaptureOwner?.display == .first { HvfMouseCaptureText() }
    }
}

struct HvfMouseCaptureText: View {
    var body: some View {
        Text("Mouse captured. Press ⌃⌘M to release it.")
            .font(.callout)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(.regularMaterial, in: Capsule())
            .padding(12)
            .allowsHitTesting(false)
            .accessibilityIdentifier("bridgevm.runtime.mouseCaptured")
    }
}
#endif
