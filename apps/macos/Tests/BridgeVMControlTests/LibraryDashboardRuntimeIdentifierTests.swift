import AppKit
import SwiftUI
import XCTest
@testable import BridgeVMControl

@MainActor
final class LibraryDashboardRuntimeIdentifierTests: XCTestCase {
    /// Restart and Pause had identifiers; Shut Down, the one beside them, had none.
    func testEveryRuntimeButtonHasAnIdentifier() async throws {
        let elements = try await Self.renderRunningControls()
        for title in ["Shut Down", "Restart", "Pause"] {
            let button = try XCTUnwrap(elements.first { $0.role == "AXButton" && $0.label == title },
                                       "no \(title) button in \(elements)")
            XCTAssertEqual(button.identifier,
                           "bridgevm.dashboard.runtime.\(title == "Shut Down" ? "stop" : title.lowercased())")
        }
    }

    /// A snapshot of a stopped VM showed Open Display, and Shut Down, Restart and Pause in grey, as if Windows ran.
    func testAStoppedVMsSnapshotOffersNoRuntimeButtons() async throws {
        let elements = try await Self.renderRunningControls {
            $0.connectionState = .stopped
            XCTAssertNotNil($0.reserveRuntimeMutation(kind: .snapshot))
        }
        XCTAssertEqual(elements.first { $0.identifier == "bridgevm.dashboard.primary" }?.label, "Working…")
        XCTAssertFalse(elements.contains { $0.identifier?.hasPrefix("bridgevm.dashboard.runtime.") == true }, "\(elements)")
    }

    /// While Windows shuts down, the wait sentence sat in the Shut Down icon's column: a narrow block
    /// beside Open Display that pushed Restart and Pause aside. It now starts under Open Display.
    func testTheShutDownWaitSitsUnderTheActions() async throws {
        let elements = try await Self.renderRunningControls { $0.stopWait = .windowsClosingApps }
        func frame(_ id: String) throws -> NSRect {
            try XCTUnwrap(elements.first { $0.identifier == id }?.frame, "no \(id) in \(elements)")
        }
        let primary = try frame("bridgevm.dashboard.primary")
        let wait = try frame("bridgevm.dashboard.runtime.stop-wait")
        let stop = try frame("bridgevm.dashboard.runtime.stop")
        let restart = try frame("bridgevm.dashboard.runtime.restart")
        XCTAssertEqual(wait.minX, primary.minX, accuracy: 1, "the sentence starts under Open Display")
        XCTAssertLessThan(wait.maxY, primary.minY, "and below it (AppKit frames grow upwards)")
        XCTAssertEqual(stop.midY, restart.midY, accuracy: 1, "the runtime icons stay on one line")
    }

    private typealias Element = (role: String?, label: String?, identifier: String?, frame: NSRect)

    private static func renderRunningControls(_ change: (HvfEngineSession) -> Void = { _ in }) async throws -> [Element] {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        let saved = f.config()
        f.save(saved)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        session.connectionState = .booting
        change(session)
        let controls = LibraryDashboardRuntimeControls(config: saved, model: library.model(for: saved),
            library: library, session: session, showAdvanced: {}, showSettings: {})
        let host = NSHostingView(rootView: controls.frame(width: 900))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        func enhanced(_ on: Bool) {
            _ = NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"),
                                             with: on as NSNumber, with: "AXEnhancedUserInterface")
        }
        enhanced(true)
        defer { enhanced(false) }
        await FirstRunOptionalRecoveryFixture.settle(host)
        return elements(in: host)
    }

    private static func elements(in root: NSView) -> [Element] {
        func get(_ object: NSObject, _ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
        }
        func frame(_ object: NSObject) -> NSRect {
            let selector = NSSelectorFromString("accessibilityFrame")
            guard object.responds(to: selector) else { return .zero }
            typealias Getter = @convention(c) (AnyObject, Selector) -> NSRect
            return unsafeBitCast(object.method(for: selector), to: Getter.self)(object, selector)
        }
        var found: [Element] = []
        var pending: [NSObject] = [root]
        var seen = Set<ObjectIdentifier>()
        while let object = pending.popLast(), seen.count < 5_000 {
            guard seen.insert(ObjectIdentifier(object)).inserted else { continue }
            found.append((get(object, "accessibilityRole") as? String, get(object, "accessibilityLabel") as? String,
                          get(object, "accessibilityIdentifier") as? String, frame(object)))
            pending.append(contentsOf: (get(object, "accessibilityChildren") as? [Any] ?? []).compactMap { $0 as? NSObject })
        }
        return found
    }
}
