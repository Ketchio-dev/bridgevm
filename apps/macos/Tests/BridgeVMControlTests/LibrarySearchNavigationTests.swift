import AppKit
import SwiftUI
import XCTest
@testable import BridgeVMControl

@MainActor
final class LibrarySearchNavigationTests: XCTestCase {
    private struct ListHost: View {
        let library: LibraryModel
        let didSelect: () -> Void
        @State private var query = ""

        var body: some View {
            LibraryWorkspaceList(library: library, query: $query, didSelect: didSelect)
        }
    }

    func testGuestSearchFindsRenamedVMsAlongsideOrdinaryMatches() throws {
        let f = try HvfRuntimeSessionStoreFixture(); defer { f.clean() }
        let library = f.library()
        var linux = f.config("build-01"), imported = f.config("work-02"), legacy = f.config("old")
        linux.bootMode = HvfLinuxGuest.bootMode
        linux.name = "Compiler"; linux.displayName = linux.name
        imported.bootMode = nil // Windows disk imports omit the boot mode.
        imported.name = "Office"; imported.displayName = imported.name
        legacy.backendKind = "fast-vz"
        legacy.bootMode = "linux"
        var windows = f.config("tools")
        windows.name = "Linux Tools"; windows.displayName = windows.name
        library.vms = [windows, legacy, imported, linux]

        func matches(_ query: String) -> [String] {
            LibraryWorkspaceList(library: library, query: .constant(query))
                .matchingVMs(pinned: [linux.slug]).map(\.slug)
        }
        XCTAssertEqual(matches("  LiNuX\n"), [linux.slug, windows.slug])
        XCTAssertEqual(matches("windows"), [windows.slug, imported.slug])
        XCTAssertEqual(matches("ndo"), [windows.slug, imported.slug])
        XCTAssertEqual(matches("work-02"), [imported.slug])
    }

    func testArrowsPreviewPinnedMatchesAndReturnOnlySelectsDetails() async throws {
        let f = try HvfRuntimeSessionStoreFixture(); defer { f.clean() }
        let suite = "library-search-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = f.library()
        library.pinDefaults = defaults
        var a = f.config("a"), b = f.config("b"), c = f.config("c")
        a.name = "Lab"; b.name = "Lab"; c.displayName = "Lab C"
        let inventory = [a, f.config("other"), b, c]
        library.vms = inventory
        library.selectedID = "other"
        library.setPinned(true, for: b)
        var spoken: [String] = [], opened: [String] = []
        let post = HvfNoticeAnnouncement.post
        HvfNoticeAnnouncement.post = { spoken.append($0) }
        defer { HvfNoticeAnnouncement.post = post }
        var presentation = LibraryWindowPresentation()
        let binding = Binding(get: { presentation }, set: { presentation = $0 })
        let menu = try XCTUnwrap(LibraryVirtualMachineMenuItems(library: library, presentation: binding))
        let host = NSHostingView(rootView: ListHost(library: library) { opened.append(library.selectedID ?? "") }
            .environment(\.libraryWindowPresentation, binding))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 760),
                              styleMask: [], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        await FirstRunOptionalRecoveryFixture.settle(host)
        let field = try XCTUnwrap(FirstRunOptionalRecoveryFixture.fields(host).first)
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        let down = #selector(NSResponder.moveDown(_:)), up = #selector(NSResponder.moveUp(_:))
        let enter = #selector(NSResponder.insertNewline(_:))
        editor.insertText("lab", replacementRange: NSRange(location: 0, length: 0))
        await FirstRunOptionalRecoveryFixture.settle(host)
        // Count only work caused by navigation, not constructing the rows and their menus.
        let sessions = f.runtimeConfigs.count
        editor.doCommand(by: enter)
        editor.doCommand(by: down)
        editor.doCommand(by: down)
        editor.doCommand(by: down)
        XCTAssertEqual(spoken, ["Lab, VM ID b", "Lab, VM ID a", "c"])
        editor.doCommand(by: down) // Clamp at the end rather than wrapping.
        editor.doCommand(by: up)
        XCTAssertEqual(library.selectedID, "other")
        XCTAssertTrue(opened.isEmpty)
        XCTAssertEqual(presentation.searchPreviewID, "a", "Commands can arrive before SwiftUI redraws")
        XCTAssertNil(LibraryVirtualMachineMenuItems(library: library, presentation: binding))
        menu.requestSettings()
        XCTAssertNil(presentation.settingsRequest, "A preview must not open the previously selected VM’s settings")
        XCTAssertTrue(window.firstResponder === editor)
        editor.doCommand(by: enter)
        XCTAssertEqual(opened, ["a"])
        XCTAssertNil(presentation.searchPreviewID)
        let committed = try XCTUnwrap(LibraryVirtualMachineMenuItems(library: library, presentation: binding))
        XCTAssertEqual(committed.config.slug, "a")
        committed.requestSettings()
        XCTAssertEqual(presentation.settingsRequest?.slug, "a")

        editor.doCommand(by: down)
        field.cell?.setAccessibilityValue("La") // Still matches both Labs, but the old choice is gone.
        editor.doCommand(by: enter)
        field.cell?.setAccessibilityValue("missing")
        editor.doCommand(by: up)
        editor.doCommand(by: enter)
        XCTAssertEqual(opened, ["a"])
        field.cell?.setAccessibilityValue("Lab C")
        editor.doCommand(by: enter)
        XCTAssertEqual(opened, ["a", "c"])
        editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        editor.doCommand(by: enter)
        XCTAssertEqual(opened, ["a", "c"], "Escape also clears the keyboard choice")
        XCTAssertEqual(library.vms, inventory)
        XCTAssertEqual(f.runtimeConfigs.count, sessions)
        XCTAssertEqual(f.installCount, 0)
    }

    func testCommandFAndReturnLeaveCompactSearchEvenForTheCurrentVM() async throws {
        let f = try LibraryDashboardNavigationFixture(); defer { f.clean() }
        let first = try XCTUnwrap(f.library.vms.first)
        for i in 1...12 {
            var other = first
            other.id = "vm-\(i)"; other.name = "VM \(i)"
            f.library.vms.append(other)
        }
        let host = NSHostingController(rootView: ContentView(library: f.library))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 720),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.contentViewController = host
        window.setContentSize(NSSize(width: 640, height: 720))
        defer { window.contentViewController = nil }
        func search() -> NSTextField? {
            FirstRunOptionalRecoveryFixture.fields(host.view).first {
                $0.cell?.accessibilityIdentifier() == LibrarySearchTextField.identifier
            }
        }
        func lastRowVisible(in view: NSView) -> Bool {
            if let scroll = view as? NSScrollView, let document = scroll.documentView,
               document.bounds.height > window.contentLayoutRect.height {
                let visible = scroll.documentVisibleRect
                let gap = document.isFlipped ? document.bounds.maxY - visible.maxY : visible.minY - document.bounds.minY
                return gap < LibraryVMEmblem.size.height // Less than one row left offscreen.
            }
            return view.subviews.contains { lastRowVisible(in: $0) }
        }
        func waitFor(_ ready: () -> Bool) async throws {
            for _ in 0..<50 {
                host.view.layoutSubtreeIfNeeded()
                if ready() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("Compact search did not reach the expected state")
        }
        host.view.layoutSubtreeIfNeeded()
        let find = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "f",
            charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3))
        for attempt in 0..<2 {
            let previous = f.library.selectedID
            XCTAssertTrue(window.performKeyEquivalent(with: find))
            try await waitFor { search()?.currentEditor() != nil }
            let editor = try XCTUnwrap(search()?.currentEditor() as? NSTextView)
            if attempt == 0 { XCTAssertFalse(lastRowVisible(in: host.view)) }
            editor.doCommand(by: #selector(NSResponder.moveUp(_:)))
            try await waitFor { lastRowVisible(in: host.view) }
            XCTAssertEqual(f.library.selectedID, previous)
            XCTAssertTrue(window.firstResponder === editor)
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            try await waitFor { search() == nil }
            XCTAssertEqual(f.library.selectedID, "vm-12")
        }
        XCTAssertFalse(window.isVisible)
    }
}
