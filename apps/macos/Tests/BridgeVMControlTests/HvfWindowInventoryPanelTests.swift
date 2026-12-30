import AppKit
import SwiftUI
import XCTest
@testable import BridgeVMControl

final class HvfWindowInventoryPanelTests: XCTestCase {
    @MainActor
    func testReturnRestoresTheOnlyWindowMatchingTheQuery() async throws {
        let rig = try HvfAppWindowsRig.Rig(); defer { rig.clean() }
        let model = HvfWindowInventoryController(session: rig.session)
        let host = NSHostingView(rootView: HvfWindowInventoryPanel(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 320), styleMask: [], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil; model.stop() }
        model.start()
        try rig.answer([("42", -32000, -32000, 160, 28, "Café 한글")], tokens: ["42": "min=1"])
        model.poll()
        await FirstRunOptionalRecoveryFixture.settle(host)
        let field = try XCTUnwrap(FirstRunOptionalRecoveryFixture.fields(host).first { $0.isEditable })
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        func submit(_ value: String) {
            editor.string = value
            _ = field.delegate?.control?(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
        }
        submit("   ")
        XCTAssertEqual(rig.agent, rig.lists)
        submit("CAFE")
        XCTAssertTrue(rig.agent.last?.hasPrefix("WINRESTORE focus:42:7:") == true)
    }

    @MainActor
    func testSearchSelectAndRestoreByKeyboard() async throws {
        let rig = try HvfAppWindowsRig.Rig(); defer { rig.clean() }
        let model = HvfWindowInventoryController(session: rig.session)
        model.start()
        let post = HvfNoticeAnnouncement.post
        var spoken: [String] = []
        HvfNoticeAnnouncement.post = { spoken.append($0) }
        defer { HvfNoticeAnnouncement.post = post }
        var closed = false
        let panel = HvfWindowInventoryPanel(model: model).environment(\.hvfCloseSheet) { closed = true }
        let host = NSHostingView(rootView: panel)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 320), styleMask: [], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; model.stop() }
        await FirstRunOptionalRecoveryFixture.settle(host)
        let exe = "exe=" + Data("Notepad.exe".utf8).base64EncodedString()
        try rig.answer([("41", 0, 0, 500, 400, "Other"), ("42", 0, 0, 500, 400, "Draft"),
                        ("43", -32000, -32000, 160, 28, "Notes")], tokens: ["42": exe, "43": exe + " min=1"])
        model.poll()
        await FirstRunOptionalRecoveryFixture.settle(host)
        let field = try XCTUnwrap(FirstRunOptionalRecoveryFixture.fields(host).first { $0.isEditable })
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        func press(_ key: Selector) {
            _ = field.delegate?.control?(field, textView: editor, doCommandBy: key)
        }
        editor.string = "DraFT"
        press(#selector(NSResponder.moveDown(_:)))
        XCTAssertTrue(spoken.last?.contains("Draft") == true)
        editor.string = "notepad"
        press(#selector(NSResponder.insertNewline(_:))) // filtering clears the previous selection
        press(#selector(NSResponder.moveDown(_:)))
        press(#selector(NSResponder.moveDown(_:)))
        XCTAssertTrue(spoken.last?.contains("Notes, Notepad.exe · Minimized") == true)
        XCTAssertEqual(rig.agent, rig.lists)
        press(#selector(NSResponder.insertNewline(_:)))
        press(#selector(NSResponder.insertNewline(_:)))
        let command = try XCTUnwrap(rig.agent.last)
        XCTAssertTrue(command.hasPrefix("WINRESTORE focus:43:7:"))
        XCTAssertEqual(rig.agent.filter { $0.hasPrefix("WINRESTORE") }, [command])
        try rig.log("BVAGENT \(command) -> OK WINRESTORE\n")
        model.poll()
        await FirstRunOptionalRecoveryFixture.settle(host)
        XCTAssertFalse(closed)
        try rig.answer([("43", 0, 0, 500, 400, "Notes")], foreground: "43")
        model.poll()
        await FirstRunOptionalRecoveryFixture.settle(host)
        XCTAssertTrue(closed)
    }
}
