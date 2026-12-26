import AppKit
import SwiftUI
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfEngineViewEventFeedTests: XCTestCase {
    /// Advanced Controls drew an empty 220 pt black pane under "Guest Tools activity" until Windows ran.
    func testAnEmptyActivityFeedSaysSo() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        let saved = fixture.config()
        fixture.save(saved)
        let library = fixture.library()
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        // The content without the view's attach and readiness onAppear actions, redrawn when the session changes.
        let host = NSHostingView(rootView: Content(session: session))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 2600),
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
        XCTAssertTrue(Self.identifiers(in: host).contains("bridgevm.runtime.events.empty"))

        session.events = [.serviceStart(tMs: 1)]
        await FirstRunOptionalRecoveryFixture.settle(host)
        XCTAssertFalse(Self.identifiers(in: host).contains("bridgevm.runtime.events.empty"))

        session.handle(.ready(host: "WIN v3-share2 agent=0123456789abcdef", tMs: 2))
        await FirstRunOptionalRecoveryFixture.settle(host)
        XCTAssertTrue(Self.identifiers(in: host).contains("bridgevm.runtime.events.agent-id"))
        session.handle(.unknown(HvfGuestResetRecord.processRecreation))
        await FirstRunOptionalRecoveryFixture.settle(host)
        XCTAssertFalse(Self.identifiers(in: host).contains("bridgevm.runtime.events.agent-id"))
    }

    private struct Content: View {
        @ObservedObject var session: HvfEngineSession
        var body: some View { HvfEngineView(session: session).content }
    }

    private static func identifiers(in root: NSView) -> Set<String> {
        func get(_ object: NSObject, _ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
        }
        var found = Set<String>()
        var pending: [NSObject] = [root]
        var seen = Set<ObjectIdentifier>()
        while let object = pending.popLast(), seen.count < 5_000 {
            guard seen.insert(ObjectIdentifier(object)).inserted else { continue }
            if let id = get(object, "accessibilityIdentifier") as? String { found.insert(id) }
            pending.append(contentsOf: (get(object, "accessibilityChildren") as? [Any] ?? []).compactMap { $0 as? NSObject })
        }
        return found
    }
}
