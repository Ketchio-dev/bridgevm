import AppKit
import SwiftUI
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfRuntimeKeyboardLayoutTests: XCTestCase {
    private func editableField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable { return field }
        return view.subviews.lazy.compactMap { self.editableField(in: $0) }.first
    }

    func testLeavingTheFieldDoesNotResendAnUnconfirmedDraft() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            try fixture.negotiateOrderedInput(session)
            let draft = session.keyboardDraft
            draft.text = "café"
            try autoreleasepool {
                let host = NSHostingView(rootView: HvfRuntimeKeyboardInput(session: session))
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 324, height: 140),
                                      styleMask: [], backing: .buffered, defer: true)
                window.contentView = host
                defer { window.contentView = nil }
                host.layoutSubtreeIfNeeded()
                let field = try XCTUnwrap(editableField(in: host))
                XCTAssertTrue(window.makeFirstResponder(field))
                let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
                editor.insertNewline(nil) // Return, without posting an event.
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                let attempt = try XCTUnwrap(draft.unconfirmed)
                let sent = try fixture.commands()
                XCTAssertEqual(sent.filter { $0.hasPrefix("TEXTINPUT ") }.count, 1)
                let later = Date().addingTimeInterval(40)
                session.inputDriver.now = { later }
                session.poll()
                XCTAssertTrue(session.inputStopped)
                XCTAssertNil(session.submittedKeyboardDraft)
                XCTAssertTrue(window.makeFirstResponder(field))
                XCTAssertNotNil(field.currentEditor())
                XCTAssertTrue(window.makeFirstResponder(nil))
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                XCTAssertEqual(draft.unconfirmed, attempt)
                XCTAssertEqual(draft.text, "café")
                XCTAssertEqual(try fixture.commands(), sent)
                XCTAssertNil(try fixture.bytes(fixture.input))
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
    }

    func testReselectedEditorReceivesOnlyItsOwnConfirmation() throws {
        let a = try HvfRuntimeKeyboardDraftFixture(), b = try HvfRuntimeKeyboardDraftFixture()
        defer { a.remove(); b.remove() }
        try a.withSession { first in
            try b.withSession { second in
                try a.negotiateOrderedInput(first)
                let draft = first.keyboardDraft
                second.keyboardDraft.text = "other VM"
                let buttons = InstallCancellationButtonProbe()
                try autoreleasepool {
                    @MainActor func editor(_ session: HvfEngineSession) -> some View {
                        HvfRuntimeKeyboardInput(session: session).id(ObjectIdentifier(session))
                            .buttonStyle(InstallCancellationProbeStyle(probe: buttons))
                    }
                    let host = NSHostingView(rootView: editor(first))
                    @MainActor func sendButton(_ view: NSView) -> InstallCancellationButtonProbe.Entry? {
                        if let entry = buttons.entries[ObjectIdentifier(view)] { return entry }
                        for child in view.subviews {
                            if let entry = sendButton(child) { return entry }
                        }
                        return nil
                    }
                    defer { buttons.entries.removeAll() }
                    host.frame = NSRect(x: 0, y: 0, width: 324, height: 140)
                    @MainActor func show(_ session: HvfEngineSession) throws -> String {
                        host.rootView = editor(session)
                        host.layoutSubtreeIfNeeded()
                        return try XCTUnwrap(editableField(in: host)).stringValue
                    }
                    draft.text = "café"
                    XCTAssertEqual(try show(second), "other VM")
                    XCTAssertEqual(try show(first), "café")
                    for edited in [false, true] {
                        draft.text = "café"
                        // Only the installed editor matters; SwiftUI can defer dismantling the last one.
                        XCTAssertEqual(try show(first), "café")
                        let send = try XCTUnwrap(sendButton(host))
                        XCTAssertTrue(send.enabled)
                        send.activateIfEnabled()
                        let command = try XCTUnwrap(a.commands().last)
                        XCTAssertTrue(command.hasPrefix("TEXTINPUT "))
                        let id = try XCTUnwrap(command.split(separator: " ").dropFirst().first)
                        XCTAssertEqual(try show(second), "other VM")
                        XCTAssertEqual(try show(first), "café")
                        XCTAssertNotNil(first.submittedKeyboardDraft)
                        XCTAssertFalse(try XCTUnwrap(sendButton(host)).enabled)
                        send.activateIfEnabled() // A retained callback must not dispatch twice.
                        if edited { draft.text = "cafe\u{301}" }
                        try a.appendLog("BVAGENT CMD TEXTINPUT \(id) exit=0\nBVINPUT_INSERTED \(id) 8\nBVAGENT END TEXTINPUT \(id)\n")
                        first.poll()
                        XCTAssertNil(draft.unconfirmed)
                        XCTAssertEqual(Array(draft.text.utf8), Array((edited ? "cafe\u{301}" : "").utf8))
                        XCTAssertEqual(second.keyboardDraft.text, "other VM")
                        XCTAssertEqual(try a.commands().filter { $0.hasPrefix("TEXTINPUT ") }.count, edited ? 2 : 1)
                    }
                }
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
        }
    }

    func testPasteWarningWrapsAtCompactWidthEvenWithClipboardSharingOff() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            XCTAssertFalse(session.config.clipboardSync)
            @MainActor func size(_ draft: String) -> CGSize {
                session.keyboardDraft.text = draft
                let view = HvfRuntimeKeyboardInput(session: session)
                return NSHostingView(rootView: view.frame(width: 324)).fittingSize
            }
            autoreleasepool {
                let plain = size("First line")
                XCTAssertGreaterThan(plain.height, 0)
                for text in ["First\nSecond", "한 줄"] {
                    let warned = size(text)
                    XCTAssertEqual(warned.width, 324)
                    XCTAssertGreaterThan(warned.height, plain.height + 20, "Visible guidance below the field")
                }
            }
        }
    }

    func testCompactDraftFieldShowsItsWholePrompt() async throws {
        let fixture = try HvfOwnedRuntimeFixture(readyForLaunch: false)
        defer { fixture.clean() }
        let host = NSHostingView(rootView: HvfRuntimeKeyboardInput(session: fixture.session()))
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 324, height: 80),
                              styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        await Task.yield()
        host.layoutSubtreeIfNeeded()

        let field = try XCTUnwrap(editableField(in: host))
        let prompt = try XCTUnwrap(field.placeholderString)
        XCTAssertEqual(prompt, "Text to send to Windows")
        let font = try XCTUnwrap(field.font)
        let promptWidth = (prompt as NSString).size(withAttributes: [.font: font]).width
        XCTAssertGreaterThanOrEqual(field.bounds.width, promptWidth)
    }
}
