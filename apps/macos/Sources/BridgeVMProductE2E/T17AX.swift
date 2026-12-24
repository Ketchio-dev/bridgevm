import ApplicationServices
import Foundation

/// Accessibility reads of the product app. SwiftUI and AppKit replace elements while they update, so a
/// read of a stale or busy element is `transient` and T17AXPoll reads the tree again.
enum T17AX {
    /// nil when the element does not advertise the attribute: reading one it lacks can fail with -25200.
    static func attribute(_ node: AXUIElement, _ name: String) throws -> AnyObject? {
        var names: CFArray?
        let status = AXUIElementCopyAttributeNames(node, &names)
        guard status == .success else { throw failure("AXAttributeNames", status) }
        guard (names as? [String])?.contains(name) == true else { return nil }
        return try copy(node, name)
    }

    static func string(_ node: AXUIElement, _ name: String) throws -> String? { try attribute(node, name) as? String }

    /// The element and everything under it. An application is walked through its windows only: nothing T17
    /// drives is in the menu bar, whose Help search field can keep failing AXChildren with -25200.
    static func nodes(under root: AXUIElement) throws -> [AXUIElement] {
        var pid: pid_t = 0
        let isApplication = AXUIElementGetPid(root, &pid) == .success && root == AXUIElementCreateApplication(pid)
        return try walk(root) { node in
            node == root && isApplication ? try copy(node, kAXWindowsAttribute) as? [AXUIElement] ?? [] : try children(node)
        }
    }

    static func children(_ node: AXUIElement) throws -> [AXUIElement] {
        try [kAXChildrenAttribute, kAXWindowsAttribute].flatMap { try copy(node, $0) as? [AXUIElement] ?? [] }
    }

    static func walk<Node: Hashable>(_ root: Node, limit: Int = 12_000, related: (Node) throws -> [Node]) throws -> [Node] {
        var found = [root], seen: Set = [root], index = 0
        while index < found.count {
            for node in try related(found[index]) where seen.insert(node).inserted {
                guard found.count < limit else {
                    throw T17Blocker(code: "ui-element-missing", detail: "accessibility tree has more than \(limit) nodes")
                }
                found.append(node)
            }
            index += 1
        }
        return found
    }

    /// The one node with this identifier, or, without `roles`, the first. A node that cannot be read is
    /// reported only when nothing matches, so an unreadable tree never counts as absence.
    static func find<Node: Hashable>(_ identifier: String, roles: Set<String>? = nil, in nodes: [Node],
                                     read: (Node, String) throws -> String?) throws -> Node? {
        var matches: Set<Node> = [], unreadable: Error?
        for node in nodes {
            do {
                // Role first: a text area's AXIdentifier can keep failing with -25200.
                if let roles { guard let role = try read(node, kAXRoleAttribute), roles.contains(role) else { continue } }
                guard try read(node, kAXIdentifierAttribute).map(T17CodedIdentifier.base) == identifier else { continue }
                if roles == nil { return node }
                matches.insert(node)
            } catch { unreadable = unreadable ?? error }
        }
        guard matches.count < 2 else {
            throw T17Blocker(code: "ui-element-missing", detail: "ambiguous accessibility identity: \(identifier)")
        }
        if matches.isEmpty, let unreadable { throw unreadable }
        return matches.first
    }

    private static func copy(_ node: AXUIElement, _ name: String) throws -> AnyObject? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(node, name as CFString, &value)
        if status == .noValue || status == .attributeUnsupported { return nil }
        guard status == .success else { throw failure(name, status) }
        return value
    }

    private static func failure(_ name: String, _ status: AXError) -> T17Blocker {
        T17Blocker(code: "ui-element-missing", detail: "\(name) read failed; ax_error=\(status.rawValue)",
                   transient: [.failure, .invalidUIElement, .cannotComplete].contains(status))
    }
}

enum T17AXPoll {
    /// Reads until there is a value. A tree that keeps changing gets at least three reads, whatever the timeout.
    static func until<Value>(
        timeout: TimeInterval, now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        pause: () -> Void = { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) },
        missing: () -> T17Blocker, read: () throws -> Value?
    ) throws -> Value {
        let deadline = now() + timeout
        var reads = 0
        while true {
            var transient: T17Blocker?
            do { if let value = try read() { return value } }
            catch let blocker as T17Blocker where blocker.transient { transient = blocker }
            reads += 1
            if now() >= deadline, transient == nil || reads >= 3 {
                let missing = missing()
                throw transient.map { T17Blocker(code: missing.code, detail: "\(missing.detail); \($0.detail)") } ?? missing
            }
            pause()
        }
    }
}

/// The app carries state the harness reads as an accessibility identifier suffix,
/// "<identifier>.<code>", because VoiceOver reads labels and values but never identifiers.
enum T17CodedIdentifier {
    private static let coded = ["bridgevm.create.error", "bridgevm.windows.runtime.state",
                                "bridgevm.windows.runtime.start.failure"]

    /// The identifier a lookup matches, without its code.
    static func base(_ identifier: String) -> String { coded.first { identifier.hasPrefix($0 + ".") } ?? identifier }

    static func code(_ identifier: String?) -> String? {
        guard let identifier, base(identifier) != identifier else { return nil }
        return String(identifier.dropFirst(base(identifier).count + 1))
    }
}
