import AppKit
import SwiftUI
import XCTest
@testable import BridgeVMControl

/// What a keyboard or VoiceOver user needs where a mouse user has a button or sees the change.
@MainActor
final class KeyboardAccessTests: XCTestCase {
    /// The palette's field is accessible through its cell: a label set on the control never reached VoiceOver.
    /// The arrow keys move the selection while the field keeps the focus, so the selected command is spoken.
    func testThePaletteFieldIsNamedAndSpeaksTheSelectedCommand() async throws {
        let fixture = try LibraryDashboardNavigationFixture(); defer { fixture.clean() }
        var spoken: [String] = []
        let post = HvfNoticeAnnouncement.post
        HvfNoticeAnnouncement.post = { spoken.append($0) }
        defer { HvfNoticeAnnouncement.post = post }
        let host = NSHostingView(rootView: CommandPaletteView(library: fixture.library, createAction: {}))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 400), styleMask: [], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil }
        await FirstRunOptionalRecoveryFixture.settle(host)
        let field = try XCTUnwrap(FirstRunOptionalRecoveryFixture.fields(host).first)
        XCTAssertEqual(field.cell?.accessibilityLabel(), "Search commands or VMs")
        XCTAssertEqual(field.cell?.accessibilityIdentifier(), "bridgevm.palette.search")
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        _ = field.delegate?.control?(field, textView: editor, doCommandBy: #selector(NSResponder.moveDown(_:)))
        XCTAssertEqual(spoken, ["New VM"])

        // The same pinned title can start a different VM on each row.
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        let library = fixture.library
        let suite = "spoken-pins-" + UUID().uuidString
        library.pinDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { library.pinDefaults.removePersistentDomain(forName: suite) }
        for vm in [f.config("home"), f.config("work")] {
            library.pinDefaults.set(["demo.notes": "Notes"], forKey: HvfGuestStartApps.pinsKey(root: fixture.root, slug: vm.slug))
            library.vms.append(vm)
        }
        field.stringValue = "notes"
        field.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: field))
        await FirstRunOptionalRecoveryFixture.settle(host)
        for _ in 0..<2 {
            _ = field.delegate?.control?(field, textView: editor, doCommandBy: #selector(NSResponder.moveDown(_:)))
        }
        XCTAssertEqual(spoken.suffix(2), ["Open Notes, Start home", "Open Notes, Start work"])
    }

    /// With the library in front, Duplicate, Move and Delete were only in menus a mouse opens.
    func testTheMenuBarHasTheSelectedVMsActionsWhileTheLibraryIsInFront() async throws {
        guard #available(macOS 14.4, *) else { throw XCTSkip("Native SwiftUI menu hosting requires macOS 14.4") }
        let f = try HvfRuntimeSessionStoreFixture(); defer { f.clean() }
        let config = f.config("menu")
        XCTAssertTrue(VMLibrary.save(config, rootURL: f.root))
        _ = NSApplication.shared // sends the menu item’s action
        let library = f.library()
        library.selectedID = config.slug
        var presentation = LibraryWindowPresentation()
        let binding = Binding(get: { presentation }, set: { presentation = $0 })
        let menu = NSHostingMenu(rootView: try XCTUnwrap(LibraryVirtualMachineMenuItems(library: library, presentation: binding)))
        menu.update()
        let titles = menu.items.map(\.title)
        XCTAssertEqual(titles.first, "Start \(config.name)")
        XCTAssertEqual(menu.items.first?.keyEquivalent, "r")
        for title in ["Duplicate…", "Move to Another Folder…", "Delete…"] { XCTAssertTrue(titles.contains(title), title) }
        XCTAssertFalse(titles.contains("Settings…"), "the menu has its own, with ⌘,")
        menu.performActionForItem(at: try XCTUnwrap(titles.firstIndex(of: "Delete…")))
        for _ in 0..<50 where presentation.deletionTarget == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(presentation.deletionTarget?.slug, config.slug, library.deletionError ?? "no refusal")
    }

    /// Under an open sheet (Settings, New VM, an alert) the selected VM's menu actions are off; another window's sheet doesn't count.
    func testAnOpenSheetTurnsTheSelectedVMsActionsOff() throws {
        let f = try HvfRuntimeSessionStoreFixture(); defer { f.clean() }
        let config = f.config("menu")
        XCTAssertTrue(VMLibrary.save(config, rootURL: f.root))
        let library = f.library()
        library.selectedID = config.slug
        let window = NSWindow(), other = NSWindow()
        for each in [window, other] { each.isReleasedWhenClosed = false }
        var presentation = LibraryWindowPresentation()
        func offered(after name: Notification.Name, _ sender: NSWindow) -> Bool {
            presentation.sheetChanged(Notification(name: name, object: sender), on: window)
            return LibraryVirtualMachineMenuItems(library: library, presentation: .constant(presentation)) != nil
        }
        XCTAssertTrue(offered(after: NSWindow.willBeginSheetNotification, other))
        XCTAssertFalse(offered(after: NSWindow.willBeginSheetNotification, window))
        XCTAssertFalse(offered(after: NSWindow.didEndSheetNotification, other))
        XCTAssertTrue(offered(after: NSWindow.didEndSheetNotification, window))
    }
}
