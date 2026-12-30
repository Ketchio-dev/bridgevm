import CoreGraphics
import Foundation

extension HvfEngineSession {
    var canKeepGuestResolution: Bool {
        config.virtioGpu2d && !config.virtioGpu3d && !config.usesSecondDisplay && appWindows == nil
            && pauseAvailable && !pause.holdsInput && !guestAsleep && displayResize.view != nil
    }

    var canRequestWindowsResolution: Bool {
        canKeepGuestResolution && !isLinuxGuest && serviceStarted && !displayDriverUnbound
    }

    /// Request one desktop size without changing the VM's startup resolution or Retina preference.
    func requestWindowsResolution(_ mode: HvfDisplayResizeRequest.Size, boot: Int) {
        guard guestBoot == boot, canRequestWindowsResolution else { return }
        var size = mode
        size.scale = displayResize.sent?.scale ?? displayResize.latest?.scale
        guard appendDisplayResize(size) else {
            resolutionNotice = "Couldn’t send the resolution to Windows. Try again from the View menu."
            return
        }
        resolutionNotice = nil
        pendingResolution = "\(size.width)x\(size.height)"
        displayResize.didSend(size)
        keepsGuestResolution = true
    }

    /// Ignore earlier resize replies while Windows is still switching modes.
    func checkResolutionReply(_ output: String) {
        guard let target = pendingResolution else { return }
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.first == "BVDISPLAY", parts.contains(where: { $0 == "target=" + target }) else { continue }
            let after = parts.first(where: { $0.hasPrefix("after=") }).map(String.init)
            guard after != nil || parts.contains("virtio=none") else { continue }
            pendingResolution = nil
            if after != "after=" + target {
                keepsGuestResolution = false
                displayResize.deviceRestarted()
                flushDisplayResize()
                resolutionNotice = "Windows couldn’t switch to \(target), so BridgeVM asked it to fit the window."
            }
            return
        }
    }

    /// Hold only BridgeVM’s automatic requests. The guest is free to change its own mode.
    func setKeepGuestResolution(_ keep: Bool, boot: Int) {
        guard guestBoot == boot, canKeepGuestResolution, keepsGuestResolution != keep else { return }
        if resolutionNotice != nil { resolutionNotice = nil }
        keepsGuestResolution = keep
        if !keep {
            // The guest may have changed its mode even if the window did not move.
            displayResize.deviceRestarted()
            flushDisplayResize()
        }
    }

    /// The display view's size in points and its window's backing scale factor; `settled` (live resize
    /// ended) sends it without the debounce.
    func displayViewResized(to points: CGSize, scale: CGFloat = 1, settled: Bool) {
        displayResize.retina = config.retinaResizeSetting
        displayResize.viewResized(to: .init(points: points, scale: scale), at: ProcessInfo.processInfo.systemUptime)
        if settled {
            displayResize.settle()
            flushDisplayResize()
        }
    }

    /// The Retina setting changed while the view stays: the size for the new setting goes out now.
    func displayResizeSettingChanged() {
        if keepsGuestResolution {
            keepsGuestResolution = false
            displayResize.deviceRestarted() // Windows may have changed modes while automatic sizing was off.
        }
        displayResize.settingChanged(retina: config.retinaResizeSetting)
        #if canImport(AppKit)
        if config.usesSecondDisplay { secondDisplay.settingChanged() }
        #endif
        // The Mac screen didn't move, but its guest pixel grid can change. Reuse the
        // screen-change path to remap windows and refresh their guest bounds.
        if let apps = appWindows {
            func remapped(_ screen: HvfAppWindowsDesktop) -> HvfAppWindowsDesktop {
                .init(visibleFrame: screen.visibleFrame, backingScale: screen.backingScale, retina: config.retinaResizeSetting)
            }
            let next = remapped(apps.desktop), second = apps.second.map(remapped)
            if next != apps.desktop || second != apps.second { apps.useDesktop(next, second: second); return }
        }
        flushDisplayResize() // Even unchanged pixels can need an explicit 100% scale.
    }

    func flushDisplayResize() {
        guard !keepsGuestResolution else { return }
        displayResize.retina = config.retinaResizeSetting
        guard let size = displayResize.take(at: ProcessInfo.processInfo.systemUptime, fallback: savedDisplaySize)
        else { return }
        if appendDisplayResize(size) { displayResize.didSend(size) } else { displayResize.sendFailed() }
    }

    /// With no laid-out window, restore the saved pixel mode, or the VMM's own for Automatic, after each service start:
    /// until its first RESIZE, Windows keeps the firmware's display as a second one next to the virtio display.
    /// Keep Windows' DPI until a window supplies its actual backing scale.
    private var savedDisplaySize: HvfDisplayResizeRequest.Size? {
        guard serviceStarted, !attachedToExistingProcess,
              let mode = HvfGuestResolutionPicker.firmwareMode(config.guestResolution)
                ?? (config.virtioGpu2d || config.virtioGpu3d ? "1280x800" : nil) else { return nil }
        let parts = mode.split(separator: "x")
        guard let width = Int(parts[0]), let height = Int(parts[1]) else { return nil }
        return .init(width: width, height: height)
    }

    /// A Stop waiting for Windows leaves the window open with input on, so its size still reaches Windows.
    private func appendDisplayResize(_ size: HvfDisplayResizeRequest.Size) -> Bool {
        stopWaitsForWindows ? appendRunControl(size.command) : appendVMMControl(size.command)
    }
}

#if canImport(AppKit)
extension HvfEngineSession {
    func sendPointerClick(location: CGPoint, viewSize: CGSize, imageSize: CGSize) {
        sendPointerAction(.click, location: location, viewSize: viewSize, imageSize: imageSize)
    }

    /// `modifiers` are the guest modifiers held for the action (HvfHostKeyMapping.pointerModifiers); they reach
    /// only an agent that takes them, and are dropped otherwise. `crop`: the part of the image an app window's view
    /// shows (HvfDisplayFit), nil for the whole image.
    @discardableResult func sendPointerPress(location: CGPoint, viewSize: CGSize, imageSize: CGSize, crop: CGRect? = nil, display: HvfGuestDisplay = .first,
                                             modifiers: String = "") -> String {
        sendPointerAction(.press, location: location, viewSize: viewSize, imageSize: imageSize, crop: crop, display: display, modifiers: modifiers)
    }

    func sendPointerMove(location: CGPoint, viewSize: CGSize, imageSize: CGSize, crop: CGRect? = nil, display: HvfGuestDisplay = .first) {
        sendPointerAction(.move, location: location, viewSize: viewSize, imageSize: imageSize, crop: crop, display: display)
    }

    func sendPointerRelease(location: CGPoint, viewSize: CGSize, imageSize: CGSize, crop: CGRect? = nil, display: HvfGuestDisplay = .first,
                            modifiers: String = "", button: Int = 0) {
        let (action, agentPress): (HvfPointerAction, HvfPointerAction?) = switch button {
        case 1: (.rightRelease, nil)
        case 2: (.middleRelease, .middlePress)
        case 3: (.backRelease, .backPress)
        case 4: (.forwardRelease, .forwardPress)
        default: (.release, nil)
        }
        if let agentPress, !inputDriver.router.hasAgentPress(button: button, verb: agentPress.orderedVerb) { return }
        sendPointerAction(action, location: location, viewSize: viewSize, imageSize: imageSize, crop: crop, display: display, modifiers: modifiers)
    }

    func sendPointerRightClick(location: CGPoint, viewSize: CGSize, imageSize: CGSize) {
        sendPointerAction(.rightClick, location: location, viewSize: viewSize, imageSize: imageSize)
    }

    @discardableResult func sendPointerRightPress(location: CGPoint, viewSize: CGSize, imageSize: CGSize, crop: CGRect? = nil, display: HvfGuestDisplay = .first,
                                                  modifiers: String = "") -> String {
        sendPointerAction(.rightPress, location: location, viewSize: viewSize, imageSize: imageSize, crop: crop, display: display, modifiers: modifiers)
    }

    /// Only for an agent that takes the middle button (`guestMiddleButton`).
    @discardableResult func sendPointerMiddlePress(location: CGPoint, viewSize: CGSize, imageSize: CGSize, crop: CGRect? = nil, display: HvfGuestDisplay = .first,
                                                   modifiers: String = "") -> String {
        guard guestMiddleButton else { return "no-middle-button" }
        return sendPointerAction(.middlePress, location: location, viewSize: viewSize, imageSize: imageSize, crop: crop, display: display,
                                 modifiers: modifiers)
    }

    /// Only for an agent that takes them (`guestXButtons`): a mouse's back (3) and forward (4) buttons, as AppKit
    /// numbers them.
    @discardableResult func sendPointerXPress(button: Int, location: CGPoint, viewSize: CGSize, imageSize: CGSize,
                                              crop: CGRect? = nil, display: HvfGuestDisplay = .first, modifiers: String = "") -> String {
        guard guestXButtons, button == 3 || button == 4 else { return "no-x-button" }
        return sendPointerAction(button == 3 ? .backPress : .forwardPress, location: location, viewSize: viewSize,
                                 imageSize: imageSize, crop: crop, display: display, modifiers: modifiers)
    }

    /// Whether a press outcome went to a route: queued for the agent or written to input.ctl. Only such a press gets
    /// a release at its mouse-up; a refused one's would reach Windows alone, and a lone right up opens a context menu.
    static func pressAdmitted(_ outcome: String) -> Bool { outcome == "queued" || outcome.hasPrefix("legacy-") }

    /// An agent that advertised SCROLL_UNITS gets raw wheel units on both axes; an older agent and the
    /// VMM's HID wheel get whole vertical notches. True when a scroll request was formed.
    @discardableResult
    func sendPointerScroll(_ delta: HvfScrollAccumulator.Delta, location: CGPoint, viewSize: CGSize, imageSize: CGSize,
                           crop: CGRect? = nil, display: HvfGuestDisplay = .first, modifiers: String = "") -> Bool {
        guard !pause.holdsInput, let fit = HvfDisplayFit(viewSize: viewSize, imageSize: imageSize, crop: crop),
              let point = mappedPointer(location, viewSize: viewSize, imageSize: imageSize, crop: crop) else { return false }
        let units = inputDriver.router.takes(.scrollUnits)
        // Windows scrolls in its scaled pixels: at the 200 % a Retina request asks for, a notch moves twice the pixels.
        let sent = display == .first ? displayResize.sent : secondDisplay.resize.sent
        let windowsScale = Double(sent?.scale ?? 100) / 100
        let held = heldModifiers(modifiers)
        guard let scroll = scrollAccumulator.add(delta, guestPixelsPerPoint: 1 / fit.scale / windowsScale,
                                                 wholeNotches: !units, held: held,
                                                 inputGeneration: inputDriver.textInputGeneration) else { return false }
        flushMouseLook()
        let at = mouseCaptured ? "@here" : "@\(display.place)\(point.x)x\(point.y)"
        if units {
            _ = inputDriver.route(.pointer("scrollunits:\(scroll.vertical),\(scroll.horizontal)" + at + held), binding: inputBinding)
            return true
        }
        let command = "scroll:\(scroll.vertical / HvfScrollAccumulator.notch)" + at
        if inputDriver.route(.pointer(command + held), binding: inputBinding) == .legacy, !mouseCaptured, display == .first,
           appendLiveInput("POINTER " + command) {
            lastLegacyPlace = "\(point.x)x\(point.y)"
        }
        return true
    }

    /// Returns where the event went (queued, legacy, refused or unmapped) for the display's diagnostic.
    @discardableResult private func sendPointerAction(_ action: HvfPointerAction, location: CGPoint, viewSize: CGSize, imageSize: CGSize,
                                                      crop: CGRect? = nil, display: HvfGuestDisplay = .first, modifiers: String = "") -> String {
        // A button's release still goes, as a key-up does (sendKeyUp): a full disk can pause Windows mid-drag, and the
        // button stayed down in Windows after Resume. The probe and the agent apply it once the guest runs again.
        guard !pause.holdsInput || action.releasesButton else { return "paused" }
        guard let point = mappedPointer(location, viewSize: viewSize, imageSize: imageSize, crop: crop) else { return "unmapped" }
        if action.mayMoveGuestFocus { cancelPendingPaste("pointer pressed") }
        flushMouseLook()
        let place = mouseCaptured ? "here" : "\(display.place)\(point.x)x\(point.y)"
        let admission = inputDriver.route(.pointer("\(action.orderedVerb):" + place + heldModifiers(modifiers)),
                                          binding: inputBinding)
        // The VMM's mouse has no `here`; a button the agent still holds goes up through its cleanup.
        if admission != .legacy || mouseCaptured { return admission == .queued ? "queued" : "refused-" + inputDriver.router.routeDiagnostic(attached: attachedToExistingProcess) }
        // The VMM's mouse stays on the first display; a drag let go on the second goes up where it left the first.
        guard display == .first || canReleaseLegacyDrag(action.orderedVerb) else { return "refused-second-display" }
        let target = display == .first ? place : lastLegacyPlace
        guard appendLiveInput("POINTER \(action.legacyVerb):\(target)") else { return "refused-write" }
        lastLegacyPlace = target
        return "legacy-" + inputDriver.router.routeDiagnostic(attached: attachedToExistingProcess)
    }

    /// The `:<modifiers>` field for an agent that takes held modifiers on a pointer action, else nothing. Each
    /// request presses and releases them itself, so a drag's press and release carry their own.
    private func heldModifiers(_ modifiers: String) -> String {
        // A captured mouse's keyboard holds the modifiers themselves.
        modifiers.isEmpty || holdsPhysicalKeys || !inputDriver.router.takes(.pointerModifiers) ? "" : ":" + modifiers
    }

    private func mappedPointer(_ location: CGPoint, viewSize: CGSize, imageSize: CGSize, crop: CGRect?) -> (x: UInt16, y: UInt16)? {
        HvfDisplayCoordinates.absolutePointer(location: location, viewSize: viewSize, imageSize: imageSize, crop: crop)
    }
}
#endif
