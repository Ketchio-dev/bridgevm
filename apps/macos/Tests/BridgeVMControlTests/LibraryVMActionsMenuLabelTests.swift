import AppKit
import SwiftUI
import XCTest
@testable import BridgeVMControl

@MainActor
final class LibraryVMActionsMenuLabelTests: XCTestCase {
    /// The "…" menus were read as the symbol's own name ("More", or the system language's word for it)
    /// instead of "More Actions" or "Actions for <VM>".
    func testTheActionsMenusSayWhatTheyAre() async throws {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        let saved = f.config()
        f.save(saved)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let menus = VStack {
            LibraryVMActionsMenu(library: library, config: saved, size: CGSize(width: 26, height: 26),
                                 title: "More Actions", identifier: "bridgevm.dashboard.actions")
            LibraryVMActionsMenu(library: library, config: saved, size: CGSize(width: 26, height: 26))
        }
        let host = NSHostingView(rootView: menus.frame(width: 300, height: 120))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 120),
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

        func get(_ object: NSObject, _ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
        }
        var labels: [String: [String]] = [:]
        var pending: [NSObject] = [host]
        var seen = Set<ObjectIdentifier>()
        while let object = pending.popLast(), seen.count < 2_000 {
            guard seen.insert(ObjectIdentifier(object)).inserted else { continue }
            if let id = get(object, "accessibilityIdentifier") as? String, id.hasSuffix("actions") {
                labels[id, default: []] += [get(object, "accessibilityLabel") as? String ?? "",
                                            get(object, "accessibilityTitle") as? String ?? ""]
            }
            pending.append(contentsOf: (get(object, "accessibilityChildren") as? [Any] ?? []).compactMap { $0 as? NSObject })
        }
        print("menu labels:", labels)
        XCTAssertEqual(labels["bridgevm.dashboard.actions"]?.filter { !$0.isEmpty }.first, "More Actions")
        XCTAssertEqual(labels["bridgevm.library.vm-actions"]?.filter { !$0.isEmpty }.first, "Actions for \(saved.name)")
        for (id, names) in labels {
            XCTAssertFalse(names.contains { $0 == "More" || $0 == "더 보기" }, "\(id) reads \(names)")
        }
    }
}
