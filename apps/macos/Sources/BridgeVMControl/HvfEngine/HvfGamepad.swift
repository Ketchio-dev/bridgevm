import AppKit
import GameController

/// One complete USB report. Sample the current controller with the VM's existing
/// display link, so another VM can't take over its handlers and idle input has no timer.
struct HvfGamepadReport: Equatable {
    var buttons = 0
    var hat = 8
    var x = 16384, y = 16384, z = 0, rx = 16384, ry = 16384, rz = 0

    private static let hats = [5, 4, 3, 6, 8, 2, 7, 0, 1]

    var command: String { "GAMEPAD \(buttons) \(hat) \(x) \(y) \(z) \(rx) \(ry) \(rz)" }

    init() {}

    init(_ pad: GCExtendedGamepad) {
        let keys: [GCControllerButtonInput?] = [
            pad.buttonA, pad.buttonB, pad.buttonX, pad.buttonY, pad.leftShoulder, pad.rightShoulder,
            pad.buttonOptions, pad.buttonMenu, pad.leftThumbstickButton, pad.rightThumbstickButton,
            pad.leftTrigger, pad.rightTrigger
        ]
        for (i, key) in keys.enumerated() where key?.isPressed == true { buttons |= 1 << i }
        let d = pad.dpad
        let dx = (d.right.isPressed ? 1 : 0) - (d.left.isPressed ? 1 : 0)
        let dy = (d.up.isPressed ? 1 : 0) - (d.down.isPressed ? 1 : 0)
        // North is zero. The next seven values go clockwise. Eight releases the hat.
        hat = Self.hats[(dy + 1) * 3 + dx + 1]

        func axis(_ value: Float) -> Int { Int((min(1, max(0, value)) * 32767).rounded()) }
        x = axis((1 + pad.leftThumbstick.xAxis.value) / 2)
        y = axis((1 - pad.leftThumbstick.yAxis.value) / 2)
        z = axis(pad.leftTrigger.value)
        rx = axis((1 + pad.rightThumbstick.xAxis.value) / 2)
        ry = axis((1 - pad.rightThumbstick.yAxis.value) / 2)
        rz = axis(pad.rightTrigger.value)
    }
}

extension FBLayerView {
    func sampleGamepad() {
        guard let session, session.config.gamepadEnabled else { return }
        let focused = windowIsKey() && window?.firstResponder === self && !isHiddenOrHasHiddenAncestor
        updateGamepad(focused: focused, pad: GCController.current?.extendedGamepad)
    }

    func updateGamepad(focused: Bool, pad: @autoclosure () -> GCExtendedGamepad?) {
        guard let session, session.config.gamepadEnabled, !session.isLinuxGuest else { return }
        guard focused, guestInputAvailable, session.guestTakesInput, !session.pause.holdsInput else {
            releaseGamepad()
            return
        }
        let report = pad().map(HvfGamepadReport.init) ?? HvfGamepadReport()
        session.gamepadOwner = self
        // This USB endpoint never enters the negotiated keyboard and pointer stream.
        if report != session.gamepadReport, session.appendVMMControl(report.command) {
            session.gamepadReport = report
        }
    }

    func releaseGamepad() {
        guard let session, session.gamepadOwner === self else { return }
        let neutral = HvfGamepadReport()
        if session.gamepadReport == neutral || session.appendVMMControl(neutral.command) {
            session.gamepadReport = neutral
            session.gamepadOwner = nil
        }
    }
}
