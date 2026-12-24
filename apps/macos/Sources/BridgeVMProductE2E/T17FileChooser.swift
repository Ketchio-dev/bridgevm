import AppKit
import ApplicationServices

protocol T17FileChooserDriving {
    func open() throws -> Bool
    func panelIsPresent() throws -> Bool
    func showLocationField() throws
    func setLocation(_ path: String) throws -> Bool
    func acceptLocation() throws
    func locationFieldIsAbsent() throws -> Bool
    func acceptSelection() throws -> Bool
    func selectedPath() throws -> String?
}

/// Chooses a path in an open panel through its Go To sheet. Every step waits for what the app shows; a
/// press or key is never sent twice, and success is the closed panel plus the path the product took.
enum T17FileChooser {
    static func choose(
        path: String, timeout: TimeInterval, driver: T17FileChooserDriving,
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        pause: () -> Void = { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
    ) throws {
        guard path.hasPrefix("/") else { throw failure("path is not absolute") }
        let deadline = now() + timeout
        func wait(_ stage: String, _ ready: () throws -> Bool) throws {
            guard now() < deadline else { throw failure("timed out before \(stage)") }
            try T17AXPoll.until(timeout: deadline - now(), now: now, pause: pause,
                                missing: { failure("timed out waiting for \(stage)") }) { try ready() ? () : nil }
        }
        var alreadyOpen = false
        try wait("chooser check") { alreadyOpen = try driver.panelIsPresent(); return true }
        guard !alreadyOpen else { throw failure("a file chooser was already open") }
        try wait("chooser control", driver.open)
        try wait("file chooser", driver.panelIsPresent)
        try driver.showLocationField()
        try wait("Go To location field") { try driver.setLocation(path) }
        try driver.acceptLocation()
        try wait("Go To sheet dismissal", driver.locationFieldIsAbsent)
        try wait("enabled Open button", driver.acceptSelection)
        try wait("chooser dismissal and exact selected path") {
            guard try !driver.panelIsPresent() else { return false }
            return sameFile(try driver.selectedPath(), path)
        }
    }

    /// The panel may report the resolved form of a symlinked request path (macOS 27),
    /// so the selection counts when it names the same file, not only the same string.
    private static func sameFile(_ selected: String?, _ path: String) -> Bool {
        guard let selected, selected.hasPrefix("/") else { return false }
        if selected == path { return true }
        var chosen = stat(), requested = stat()
        guard stat(selected, &chosen) == 0, stat(path, &requested) == 0 else { return false }
        return chosen.st_dev == requested.st_dev && chosen.st_ino == requested.st_ino
    }

    static func failure(_ detail: String) -> T17Blocker { T17Blocker(code: "input-selection-failed", detail: detail) }
}

struct T17FileChooserAX: T17FileChooserDriving {
    let pid: pid_t
    let button: AXUIElement
    let result: Result

    /// The product's own field for a chooser button. A dismissed panel alone does not prove
    /// that the selected path reached the product.
    struct Result {
        let identifier: String
        let roles: Set<String>?

        init(button: String) {
            let labels = ["bridgevm.create.windows.iso", "bridgevm.create.windows.guest-payload", "bridgevm.create.windows.guest-manifest"]
            let stem = button.hasSuffix(".choose") ? String(button.dropLast(".choose".count)) : button
            if labels.contains(button) { identifier = button + ".selection"; roles = nil } else {
                identifier = stem.hasPrefix("bridgevm.first-run.") ? stem + ".path" : stem
                roles = [kAXTextFieldRole]
            }
        }
    }

    func open() throws -> Bool {
        guard (try T17AX.attribute(button, kAXEnabledAttribute) as? NSNumber)?.boolValue == true else { return false }
        // The app can answer cannotComplete once the panel is up; the panel decides.
        try perform(button, kAXPressAction, accepting: [.success, .cannotComplete])
        return true
    }

    func panelIsPresent() throws -> Bool { try panel() != nil }

    func showLocationField() throws {
        guard let panel = try panel() else { throw T17FileChooser.failure("file chooser was absent") }
        _ = T17Activation.bringToFront(pid: pid)
        try perform(panel, kAXRaiseAction, accepting: [.success])
        try key(5, flags: [.maskCommand, .maskShift])
    }

    func setLocation(_ path: String) throws -> Bool {
        guard let sheet = try locationSheet(),
              let field = try unique("PathTextField", roles: [kAXTextFieldRole, kAXComboBoxRole], in: T17AX.nodes(under: sheet))
        else { return false }
        let status = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, path as CFString)
        guard status == .success, try T17AX.string(field, kAXValueAttribute) == path else {
            throw T17FileChooser.failure("Go To field rejected the exact path; ax_error=\(status.rawValue)")
        }
        return true
    }

    func acceptLocation() throws { try key(36) }
    func locationFieldIsAbsent() throws -> Bool { try locationSheet() == nil }

    func acceptSelection() throws -> Bool {
        guard let panel = try panel(),
              let open = try T17AX.find("OKButton", roles: [kAXButtonRole], in: T17AX.nodes(under: panel), read: T17AX.string),
              (try T17AX.attribute(open, kAXEnabledAttribute) as? NSNumber)?.boolValue == true else { return false }
        try perform(open, kAXPressAction, accepting: [.success])
        return true
    }

    func selectedPath() throws -> String? {
        let nodes = try T17AX.nodes(under: AXUIElementCreateApplication(pid))
        return try T17AX.find(result.identifier, roles: result.roles, in: nodes, read: T17AX.string)
            .flatMap { try T17AX.string($0, kAXValueAttribute) }
    }

    private func panel() throws -> AXUIElement? {
        try T17AX.find("open-panel", roles: [kAXWindowRole, kAXSheetRole, "AXDialog"],
                       in: T17AX.nodes(under: AXUIElementCreateApplication(pid)), read: T17AX.string)
    }

    /// AppKit attaches a sheet as a direct child of its window. A deeper walk also reaches the column view's
    /// preview text area, whose AXIdentifier can keep failing, and then the sheet's absence cannot be shown.
    private func locationSheet() throws -> AXUIElement? {
        guard let panel = try panel() else { return nil }
        return try unique("GoToWindow", roles: [kAXSheetRole], in: T17AX.children(panel))
    }

    /// Some macOS builds leave the Go To sheet's identifiers out, so its only element with the role counts too.
    private func unique(_ identifier: String, roles: Set<String>, in nodes: [AXUIElement]) throws -> AXUIElement? {
        if let match = try T17AX.find(identifier, roles: roles, in: nodes, read: T17AX.string) { return match }
        let candidates = Set(try nodes.filter { try T17AX.string($0, kAXRoleAttribute).map(roles.contains) == true })
        guard candidates.count < 2 else { throw T17FileChooser.failure("\(identifier) was ambiguous") }
        return candidates.first
    }

    private func perform(_ element: AXUIElement, _ action: String, accepting: [AXError]) throws {
        let status = AXUIElementPerformAction(element, action as CFString)
        guard accepting.contains(status) else { throw T17FileChooser.failure("\(action) failed; ax_error=\(status.rawValue)") }
    }

    /// Session keys go to whatever app is in front, so a key is refused unless that is the product, and
    /// never sent again when the focus moved.
    private func key(_ code: CGKeyCode, flags: CGEventFlags = []) throws {
        func inFront() -> Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false),
              T17Activation.bringToFront(pid: pid), inFront() else {
            throw T17FileChooser.failure("chooser key \(code) refused: BridgeVM was not in front")
        }
        for event in [down, up] { event.flags = flags; event.post(tap: .cgSessionEventTap) }
        guard inFront() else { throw T17FileChooser.failure("focus moved while chooser key \(code) was sent") }
    }
}
