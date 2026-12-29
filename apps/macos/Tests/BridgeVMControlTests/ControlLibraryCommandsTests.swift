import AppKit
import SwiftUI
import XCTest
@testable import BridgeVMControl

@MainActor
final class ControlLibraryCommandsTests: XCTestCase {
    /// File > New VM… (Command-N) brings back a closed library window and opens Create in it.
    func testNewVMShowsTheClosedLibraryWindowWithTheCreateSheet() throws {
        let f = try LibraryDashboardNavigationFixture()
        defer { f.clean() }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ContentView(library: f.library))
        let previous = ControlLibraryWindow.window
        ControlLibraryWindow.window = window
        defer {
            ControlLibraryWindow.window = previous
            LibraryWindowRequests.shared.requestedDraft = nil
            window.attachedSheet.map { window.endSheet($0) }
            window.close()
            window.contentView = nil
        }
        XCTAssertFalse(window.isVisible)

        ControlLibraryCommands.newVM()

        XCTAssertTrue(window.isVisible, "New VM… shows the library window")
        let deadline = Date().addingTimeInterval(5)
        while window.attachedSheet == nil && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertNotNil(window.attachedSheet, "the library window opens its Create sheet")
        XCTAssertNil(LibraryWindowRequests.shared.requestedDraft, "the request is used once")
    }

    func testNewVMKeepsAnOpenCreateOrDuplicateSheet() throws {
        let f = try LibraryDashboardNavigationFixture()
        defer { f.clean() }
        let requests = LibraryWindowRequests()
        let iso = URL(fileURLWithPath: "/Volumes/Media/Win11.iso")
        var presentation = LibraryWindowPresentation()
        presentation.newVM(file: iso)
        requests.requestedDraft = NewVMDraft()
        requests.take(into: &presentation)
        XCTAssertEqual(presentation.newVMDraft.isoPath, iso.path)
        XCTAssertNil(requests.requestedDraft)

        presentation = LibraryWindowPresentation(sheet: .palette)
        requests.requestedDraft = NewVMDraft()
        requests.take(into: &presentation)
        XCTAssertEqual(presentation.sheet, .create)

        presentation = LibraryWindowPresentation()
        presentation.cloneSource = f.library.vms.first
        requests.requestedDraft = NewVMDraft()
        requests.take(into: &presentation)
        XCTAssertNil(presentation.sheet)
    }
}
