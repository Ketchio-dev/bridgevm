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

    func testSendTextKeepsLinesAndDoesNotSubmitWhileComposing() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            try fixture.negotiateOrderedInput(session)
            let draft = session.keyboardDraft
            draft.text = "First line"
            let editor = HvfDraftTextArea.Editor()
            try autoreleasepool {
                let host = NSHostingView(rootView: HvfDraftTextArea(draft: draft, editor: editor))
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 154),
                                      styleMask: [], backing: .buffered, defer: true)
                window.contentView = host
                defer { window.contentView = nil }
                host.layoutSubtreeIfNeeded()
                let view = try XCTUnwrap(editor.view)
                XCTAssertTrue(window.makeFirstResponder(view))
                XCTAssertEqual(view.string, draft.text)
                view.insertNewline(nil)
                let line = "First line\n"
                XCTAssertEqual(draft.text, line)
                let current = NSRange(location: NSNotFound, length: 0)
                view.setMarkedText("하", selectedRange: NSRange(location: 1, length: 0), replacementRange: current)
                XCTAssertTrue(view.hasMarkedText())
                XCTAssertFalse(editor.canSend(line))
                XCTAssertFalse(editor.canSend(view.string))
                view.insertText("한글 🖋", replacementRange: current)
                XCTAssertTrue(editor.canSend(draft.text))
                XCTAssertEqual(draft.text, line + "한글 🖋")
                _ = window.makeFirstResponder(nil)
                XCTAssertEqual(try fixture.commands().count, 1, "Only INPUTCAPS before Send")
            }
            XCTAssertEqual(draft.text, "First line\n한글 🖋")
        }
    }

    func testReturnAndSendUseTheTextShownAfterUndo() throws {
        for useReturn in [true, false] {
            let fixture = try HvfRuntimeKeyboardDraftFixture()
            defer { fixture.remove() }
            try fixture.withSession { session in
                try fixture.negotiateOrderedInput(session)
                let draft = session.keyboardDraft
                draft.text = "bravo"
                let buttons = InstallCancellationButtonProbe()
                try autoreleasepool {
                    let host = NSHostingView(rootView: HvfRuntimeKeyboardInput(session: session)
                        .buttonStyle(InstallCancellationProbeStyle(probe: buttons)))
                    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 324, height: 140),
                                          styleMask: [], backing: .buffered, defer: true)
                    window.contentView = host
                    defer { window.contentView = nil; buttons.entries.removeAll() }
                    host.layoutSubtreeIfNeeded()
                    let field = try XCTUnwrap(editableField(in: host))
                    XCTAssertTrue(window.makeFirstResponder(field))
                    let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
                    let undo = try XCTUnwrap(editor.undoManager)
                    editor.setSelectedRange(NSRange(location: 5, length: 0))
                    editor.insertText(" two", replacementRange: NSRange(location: NSNotFound, length: 0))
                    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                    XCTAssertEqual(draft.text, "bravo two")
                    XCTAssertTrue(undo.canUndo)
                    undo.undo()
                    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                    XCTAssertEqual(editor.string, "bravo")
                    XCTAssertEqual(draft.text, editor.string)
                    if !useReturn {
                        undo.redo()
                        XCTAssertEqual(draft.text, "bravo two")
                        undo.undo()
                        XCTAssertEqual(draft.text, "bravo")
                    }
                    if useReturn { editor.insertNewline(nil) }
                    else { try XCTUnwrap(buttons.entries.values.first).activateIfEnabled() }
                    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                    let sent = try fixture.commands().filter { $0.hasPrefix("TEXTINPUT ") }
                    XCTAssertEqual(sent.count, 1)
                    XCTAssertEqual(try XCTUnwrap(sent.first).split(separator: " ").last.map(String.init),
                                   Data("bravo".utf8).base64EncodedString())
                }
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
        }
    }

    func testSendDoesNotSubmitAPrefixWhileTextIsMarked() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            try fixture.negotiateOrderedInput(session)
            let draft = session.keyboardDraft
            draft.text = "hello "
            let buttons = InstallCancellationButtonProbe()
            try autoreleasepool {
                let host = NSHostingView(rootView: HvfRuntimeKeyboardInput(session: session)
                    .buttonStyle(InstallCancellationProbeStyle(probe: buttons)))
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 324, height: 140),
                                      styleMask: [], backing: .buffered, defer: true)
                window.contentView = host
                defer { window.contentView = nil; buttons.entries.removeAll() }
                host.layoutSubtreeIfNeeded()
                let field = try XCTUnwrap(editableField(in: host))
                XCTAssertTrue(window.makeFirstResponder(field))
                let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
                let current = NSRange(location: NSNotFound, length: 0)
                editor.setSelectedRange(NSRange(location: 6, length: 0))
                editor.setMarkedText("하", selectedRange: NSRange(location: 1, length: 0), replacementRange: current)
                XCTAssertTrue(editor.hasMarkedText())
                try XCTUnwrap(buttons.entries.values.first).activateIfEnabled()
                XCTAssertNil(draft.unconfirmed)
                XCTAssertEqual(try fixture.commands().count, 1, "Only INPUTCAPS, not the committed prefix")
                editor.insertText("한", replacementRange: current)
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                XCTAssertEqual(draft.text, "hello 한")
                XCTAssertEqual(try fixture.commands().count, 1, "Committing is not a Send")
                _ = window.makeFirstResponder(nil)
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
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
        let fixtureSession = fixture.session()
        let host = NSHostingView(rootView: HvfRuntimeKeyboardInput(session: fixtureSession))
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
        let element = try XCTUnwrap(field.cell)
        XCTAssertEqual(element.accessibilityIdentifier(), "bridgevm.runtime.keyboard.input")
        XCTAssertTrue(window.makeFirstResponder(field))
        element.setAccessibilityValue("First draft")
        await Task.yield()
        XCTAssertEqual(fixtureSession.keyboardDraft.text, "First draft")
        XCTAssertEqual(field.stringValue, "First draft")
        XCTAssertTrue(window.makeFirstResponder(nil))
        fixtureSession.keyboardDraft.text = String(repeating: "W", count: 600)
        await Task.yield()
        host.layoutSubtreeIfNeeded()
        XCTAssertLessThan(field.convert(field.bounds, to: host).maxX, host.bounds.width - 40)
    }
}
