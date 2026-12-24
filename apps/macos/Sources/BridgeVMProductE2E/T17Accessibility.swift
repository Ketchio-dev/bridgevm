import AppKit
import ApplicationServices
import Foundation

final class T17Accessibility: T17UIControlling {
    let pid: pid_t
    private var application: AXUIElement { AXUIElementCreateApplication(pid) }

    init(pid: pid_t) throws {
        guard AXIsProcessTrusted() else {
            throw T17Blocker(code: "accessibility-untrusted", detail: T17TrustDiagnostic.detail())
        }
        self.pid = pid
    }

    func waitFor(_ identifier: String, timeout: TimeInterval) throws {
        _ = try element(identifier, timeout: timeout)
    }

    func text(_ identifier: String, timeout: TimeInterval = 10) throws -> String {
        try textValue(element(identifier, timeout: timeout))
    }

    func optionalTexts(_ identifiers: Set<String>) throws -> [String: String] {
        try T17AXPoll.until(timeout: 2, missing: { missing(identifiers.sorted().joined(separator: ","), timeout: 2) }) {
            var values: [String: String] = [:], unreadable: Error?
            for node in try T17AX.nodes(under: application) where values.count < identifiers.count {
                do {
                    guard let identifier = try T17AX.string(node, kAXIdentifierAttribute) else { continue }
                    let base = T17CodedIdentifier.base(identifier)
                    guard identifiers.contains(base), values[base] == nil else { continue }
                    values[base] = try T17CodedIdentifier.code(identifier) ?? textValue(node)
                } catch { unreadable = unreadable ?? error }
            }
            if values.count < identifiers.count, let unreadable { throw unreadable }
            return values
        }
    }

    private func textValue(_ target: AXUIElement) throws -> String {
        for name in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
            if let value = try T17AX.string(target, name) { return value }
        }
        throw T17Blocker(code: "ui-element-missing", detail: "identified UI element has no text")
    }

    func press(_ identifier: String, timeout: TimeInterval = 10) throws {
        try press(identifier, role: kAXButtonRole, timeout: timeout)
    }

    /// SwiftUI exposes a disclosure group's label as an AXDisclosureTriangle, not an AXButton.
    func expand(_ identifier: String, timeout: TimeInterval = 10) throws {
        try press(identifier, role: kAXDisclosureTriangleRole, timeout: timeout)
    }

    private func press(_ identifier: String, role: String, timeout: TimeInterval) throws {
        let target = try element(identifier, role: role, timeout: timeout)
        try T17PressAction.perform(identifier: identifier, timeout: timeout,
            enabled: { (try T17AX.attribute(target, kAXEnabledAttribute) as? NSNumber)?.boolValue },
            press: { AXUIElementPerformAction(target, kAXPressAction as CFString) },
            activate: { T17Activation.bringToFront(pid: self.pid) })
    }

    func setText(_ value: String, identifier: String, timeout: TimeInterval = 10) throws {
        let target = try element(identifier, role: kAXTextFieldRole, timeout: timeout)
        guard set(value, target), AXUIElementPerformAction(target, kAXConfirmAction as CFString) == .success,
              try T17AX.string(target, kAXValueAttribute) == value else { throw notRetained(identifier) }
    }

    /// For fields whose own action or commit sends them: SwiftUI binds a value set through
    /// accessibility only while the field has focus, and confirming would submit it.
    func fill(_ value: String, identifier: String, timeout: TimeInterval = 10) throws {
        let target = try element(identifier, role: kAXTextFieldRole, timeout: timeout)
        guard AXUIElementSetAttributeValue(target, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success,
              set(value, target), try T17AX.string(target, kAXValueAttribute) == value else { throw notRetained(identifier) }
    }

    private func set(_ value: String, _ target: AXUIElement) -> Bool {
        AXUIElementSetAttributeValue(target, kAXValueAttribute as CFString, value as CFString) == .success
    }

    private func notRetained(_ identifier: String) -> T17Blocker {
        T17Blocker(code: "ui-element-missing", detail: "identified UI element did not retain exact text: \(identifier)")
    }

    func setToggle(_ enabled: Bool, identifier: String, timeout: TimeInterval = 10) throws {
        let target = try element(identifier, timeout: timeout)
        func value() -> Bool? { (attribute(target, kAXValueAttribute) as? NSNumber)?.boolValue }
        if value() == enabled { return }
        guard AXUIElementPerformAction(target, kAXPressAction as CFString) == .success, value() == enabled else {
            throw T17Blocker(code: "ui-element-missing", detail: "toggle=\(identifier) requested=\(enabled): value did not change as requested")
        }
    }

    func choose(path: String, from identifier: String, timeout: TimeInterval = 15) throws {
        let started = ProcessInfo.processInfo.systemUptime
        let button = try element(identifier, role: kAXButtonRole, timeout: timeout)
        try T17FileChooser.choose(path: path, timeout: timeout - (ProcessInfo.processInfo.systemUptime - started),
            driver: T17FileChooserAX(pid: pid, button: button, result: .init(button: identifier)))
    }

    /// The display surface's own account of the presses it received, which the app writes to the surface's
    /// accessibility help only when launched with --e2e-library-root.
    func displayPresses() -> String? {
        displaySurface().map { attribute($0, kAXHelpAttribute) as? String ?? "presses=0" }
    }

    private func displaySurface() -> AXUIElement? {
        try? T17AX.find(T17DisplayClick.surface, in: T17AX.nodes(under: application), read: T17AX.string)
    }

    func clickDisplaySurface(at spot: CGPoint, timeout: TimeInterval = 15) throws {
        var triedPlacement = false
        var displayWindow: AnyObject?
        try T17DisplayClick.click(at: spot, timeout: timeout, read: {
            guard let surface = displaySurface() else { return nil }
            let window = attribute(surface, kAXWindowAttribute)
            let focused = attribute(application, kAXFocusedWindowAttribute)
            let frame = point(surface).flatMap { origin in size(surface).map { CGRect(origin: origin, size: $0) } }
            displayWindow = window
            return T17DisplayClick.Target(value: attribute(surface, kAXValueAttribute) as? String,
                                          focused: window.flatMap { w in focused.map { CFEqual(w, $0) } } ?? false, frame: frame)
        }, post: T17DisplayClick.post, coveredBy: { point in
            let owner = T17DisplayClick.otherOwner(at: point, pid: self.pid)
            if owner != nil, !triedPlacement, let window = displayWindow {
                triedPlacement = true
                self.moveOwnedDisplay(window, awayFrom: point)
            }
            return owner
        })
    }

    private func moveOwnedDisplay(_ rawWindow: AnyObject, awayFrom click: CGPoint) {
        guard CFGetTypeID(rawWindow) == AXUIElementGetTypeID() else { return }
        let window = unsafeBitCast(rawWindow, to: AXUIElement.self)
        var owner: pid_t = 0
        var display: CGDirectDisplayID = 0
        var displayCount: UInt32 = 0
        guard AXUIElementGetPid(window, &owner) == .success, owner == pid,
              CGGetDisplaysWithPoint(click, 1, &display, &displayCount) == .success, displayCount == 1,
              let origin = point(window), let size = size(window) else { return }
        let bounds = CGDisplayBounds(display)
        let left = bounds.minX + 16
        let right = bounds.maxX - size.width - 16
        guard right > left else { return }
        // Move only the test display window. The next read checks focus, frame and coverage again.
        var destination = CGPoint(x: click.x < bounds.midX ? right : left, y: origin.y)
        if abs(destination.x - origin.x) < 16 { destination.x = destination.x == left ? right : left }
        guard abs(destination.x - origin.x) >= 16, let value = AXValueCreate(.cgPoint, &destination) else { return }
        _ = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value)
    }

    private func element(_ identifier: String, role: String? = nil, timeout: TimeInterval) throws -> AXUIElement {
        try T17AXPoll.until(timeout: timeout, missing: { missing(identifier, timeout: timeout) }) {
            let nodes = try T17AX.nodes(under: application)
            if identifier == T17CreationFailure.awaited { try T17CreationFailure.check(nodes, read: T17AX.string) }
            return try T17AX.find(identifier, roles: role.map { [$0] }, in: nodes, read: T17AX.string)
        }
    }

    private func missing(_ identifier: String, timeout: TimeInterval) -> T17Blocker {
        let windows = (attribute(application, kAXWindowsAttribute) as? [AXUIElement])?.count.description ?? "unanswered"
        let running = NSRunningApplication(processIdentifier: pid)
        return T17Blocker(code: "ui-element-missing", detail: "required accessibility identifier was not found: \(identifier); "
            + "windows=\(windows) running=\(running != nil) active=\(running?.isActive == true) timeout_s=\(timeout)")
    }

    private func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? { try? T17AX.attribute(element, name) }

    private func point(_ element: AXUIElement) -> CGPoint? {
        guard let value = attribute(element, kAXPositionAttribute),
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let axValue: AXValue = unsafeBitCast(value, to: AXValue.self)
        var point = CGPoint.zero
        return AXValueGetValue(axValue, .cgPoint, &point) ? point : nil
    }

    private func size(_ element: AXUIElement) -> CGSize? {
        guard let value = attribute(element, kAXSizeAttribute),
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let axValue: AXValue = unsafeBitCast(value, to: AXValue.self)
        var size = CGSize.zero
        return AXValueGetValue(axValue, .cgSize, &size) ? size : nil
    }
}

/// A failed creation stays on the create sheet, so waiting for the install view stops at the sheet's error code.
enum T17CreationFailure {
    static let awaited = "bridgevm.windows.install.view"
    private static let codes: Set<String> = ["template-unavailable", "invalid-vm-name", "hvf-import-invalid",
                                             "vm-materialization-failed", "library-publication-failed"]

    static func check<Node: Hashable>(_ nodes: [Node], read: (Node, String) throws -> String?) throws {
        guard let error = try? T17AX.find("bridgevm.create.error", in: nodes, read: read) else { return }
        let code = T17CodedIdentifier.code(try read(error, kAXIdentifierAttribute)) ?? ""
        throw T17Blocker(code: "vm-creation-failed", detail: "stage=create;reason=\(codes.contains(code) ? code : "creation-error-unclassified")")
    }
}
