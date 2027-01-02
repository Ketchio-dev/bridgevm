import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfRuntimeKeyboardDraftTests: XCTestCase {
    func testOnlyAChangedInputBindingReplacesTheSessionDraft() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            var config = session.config
            config.targetDiskPath += "-café"
            XCTAssertTrue(session.acceptStartConfiguration(config))
            let old = session.keyboardDraft
            old.text = "이전"
            old.submit(to: session)
            XCTAssertTrue(old.submissionRefused)
            config.nvmeBufferedIO.toggle()
            XCTAssertTrue(session.acceptStartConfiguration(config))
            XCTAssertTrue(session.keyboardDraft === old)

            config.targetDiskPath = config.targetDiskPath.decomposedStringWithCanonicalMapping
            XCTAssertTrue(session.acceptStartConfiguration(config))
            XCTAssertTrue(session.keyboardDraft.text.isEmpty)
            XCTAssertFalse(session.keyboardDraft.submissionRefused)
            session.keyboardDraft.text = "other disk"
            config.uefiVarsPath += ".other"
            XCTAssertTrue(session.acceptStartConfiguration(config))
            XCTAssertTrue(session.keyboardDraft.text.isEmpty)
        }
    }

    func testLateReceiptCannotClearTheNewGuestsIdenticalDraft() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            try fixture.negotiateOrderedInput(session)
            let old = session.keyboardDraft
            old.text = "한 줄"
            old.submit(to: session)
            let receipt = try XCTUnwrap(session.submittedKeyboardDraft)
            session.markStopped()
            var config = session.config
            config.uefiVarsPath += ".other"
            XCTAssertTrue(session.acceptStartConfiguration(config))
            XCTAssertNil(session.submittedKeyboardDraft)
            XCTAssertNil(session.keyboardDraft.unconfirmed)
            session.keyboardDraft.text = old.text
            receipt.onSent?()
            XCTAssertEqual(session.keyboardDraft.text, "한 줄")
        }
    }

    func testDelayedReceiptClearsOnlyAnUneditedDraft() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            try fixture.negotiateOrderedInput(session)
            let draft = session.keyboardDraft
            for retyped in [false, true] {
                draft.text = "café"
                draft.submit(to: session)
                let commands = try fixture.commands()
                let command = try XCTUnwrap(commands.last)
                XCTAssertTrue(command.hasPrefix("TEXTINPUT "))
                let id = try XCTUnwrap(command.split(separator: " ").dropFirst().first)
                if retyped { draft.text = "" }
                draft.text = "café" // A repeated field notification alone is not an edit.
                XCTAssertNotNil(session.submittedKeyboardDraft)
                draft.submit(to: session) // Editing must not allow a second send while pending.
                try fixture.appendLog("BVAGENT CMD TEXTINPUT \(id) exit=0\nBVINPUT_INSERTED \(id) 8\nBVAGENT END TEXTINPUT \(id)\n")
                session.poll()
                XCTAssertNil(session.submittedKeyboardDraft)
                XCTAssertNil(draft.deliveryNotice)
                XCTAssertEqual(draft.text, retyped ? "café" : "")
                XCTAssertEqual(try fixture.commands(), commands)
                XCTAssertNil(try fixture.bytes(fixture.input))
            }
        }
    }

    func testRefusalAndUnconfirmedDeliveryBelongToTheSessionDraft() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            let draft = session.keyboardDraft
            draft.text = "첫째 줄\n둘째 줄"
            draft.submit(to: session)
            XCTAssertTrue(draft.submissionRefused)
            XCTAssertNil(draft.unconfirmed)
            draft.text += "!"
            XCTAssertFalse(draft.submissionRefused)

            try fixture.negotiateOrderedInput(session)
            draft.submit(to: session)
            XCTAssertNotNil(session.legacyPaste.pending)
            session.cancelOrderedInputTarget()
            XCTAssertNil(session.submittedKeyboardDraft)
            XCTAssertNotNil(session.keyboardDraft.unconfirmed)
            XCTAssertTrue(try XCTUnwrap(draft.deliveryNotice).contains("Check what appeared"))
            XCTAssertEqual(session.keyboardDraft.text, "첫째 줄\n둘째 줄!")

            let commands = try fixture.commands()
            session.markStopped()
            XCTAssertNotNil(draft.unconfirmed, "Stopping does not confirm an unchanged draft")
            draft.text = "new draft"
            XCTAssertNil(draft.deliveryNotice)
            draft.submit(to: session)
            XCTAssertTrue(draft.submissionRefused)
            XCTAssertNil(draft.unconfirmed)
            XCTAssertTrue(try XCTUnwrap(draft.deliveryNotice).contains("Your draft is still here"))
            XCTAssertEqual(draft.text, "new draft")
            XCTAssertEqual(try fixture.commands(), commands)
            XCTAssertNil(try fixture.bytes(fixture.input))
        }
    }

    func testOversizedDraftSuggestsShorterSectionsAndKeepsTheOriginal() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            try fixture.negotiateOrderedInput(session)
            let draft = session.keyboardDraft
            let original = String(repeating: "한", count: 21_846) // 65,538 UTF-8 bytes
            draft.text = original
            draft.submit(to: session)
            XCTAssertTrue(try XCTUnwrap(draft.deliveryNotice).contains("shorter"))
            XCTAssertEqual(draft.text, original)
            XCTAssertEqual(try fixture.commands().count, 1, "Only the input handshake")
            XCTAssertNil(try fixture.bytes(fixture.input))
            draft.text = "한"
            XCTAssertNil(draft.deliveryNotice)
        }
    }

    func testDisconnectedUnicodeRefusalRetainsDraftWithoutWritingInput() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            for state in [HvfConnectionState.stopped, .booting, .timedOut] {
                session.connectionState = state
                var draft = "다시 입력할 문장 🙂"
                let original = draft

                XCTAssertEqual(HvfKeyboardDraft.submit(&draft, to: session), .refused)

                XCTAssertEqual(draft, original, "Refused text must remain editable: \(state)")
                XCTAssertEqual(session.connectionState, state)
                if state != .stopped {
                    XCTAssertEqual(session.events.last, .unknown("clipboard paste refused: guest service is not connected"))
                }
                XCTAssertNil(try fixture.bytes(fixture.control))
                XCTAssertNil(try fixture.bytes(fixture.input))
            }
        }
    }

    func testInterruptedClipboardPasteKeepsDraftAndNeverSends() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            try fixture.connect(session)
            var first = "첫 번째 문장"
            let original = first
            let encoded = Data(first.utf8).base64EncodedString()
            var sent = false
            XCTAssertEqual(HvfKeyboardDraft.submit(&first, to: session) { sent = true }, .acceptedForProcessing)
            XCTAssertEqual(first, original)
            let commands = try fixture.commands()
            XCTAssertEqual(commands.count, 1)
            let command = try XCTUnwrap(commands.first)
            XCTAssertTrue(command.contains("Set-Clipboard"))
            XCTAssertTrue(command.contains("FromBase64String('\(encoded)')"))
            XCTAssertTrue(command.contains("BVPASTE_READY "))
            let controlBefore = try fixture.bytes(fixture.control)
            XCTAssertNil(try fixture.bytes(fixture.input), "Host clipboard acceptance does not imply a paste")

            for text in ["다음 문장", "later ASCII"] {
                var draft = text
                XCTAssertEqual(HvfKeyboardDraft.submit(&draft, to: session), .refused)
                XCTAssertEqual(draft, text)
                XCTAssertEqual(session.events.last, .unknown("text input refused: clipboard paste pending"))
                XCTAssertEqual(try fixture.bytes(fixture.control), controlBefore)
                XCTAssertNil(try fixture.bytes(fixture.input))
            }
            let marker = try XCTUnwrap(session.legacyPaste.pending?.marker)
            session.cancelOrderedInputTarget()
            try fixture.appendLog("BVAGENT CMD \(marker) exit=0\n\(marker)\nBVAGENT END \(marker)\n")
            session.poll()
            XCTAssertEqual(first, original)
            XCTAssertFalse(sent)
            XCTAssertNil(try fixture.bytes(fixture.input))
        }
    }

    func testChangedOrderedOwnershipRefusesWithoutWritingToEitherTarget() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            session.connectionState = .booting
            session.beginOwnedInputBoot()
            let changed = fixture.root.appendingPathComponent("changed-input")
            session.config.evidenceDir = changed.path
            var draft = "소유권 변경 뒤 남길 문장"
            let original = draft

            XCTAssertEqual(HvfKeyboardDraft.submit(&draft, to: session), .refused)

            XCTAssertEqual(draft, original)
            XCTAssertEqual(session.events.last, .unknown("ordered input refused: unavailable, full or changed ownership"))
            XCTAssertNil(try fixture.bytes(fixture.control))
            XCTAssertNil(try fixture.bytes(fixture.input))
            XCTAssertFalse(FileManager.default.fileExists(atPath: changed.path))
        }
    }

    func testDeclinedMultilineDraftPastesOnceBeforeFollowingKey() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            try fixture.negotiateOrderedInput(session, text: ["QUEUED_DISPATCH", "FALLBACK"])
            // The draft fits ordered input, but its base64 fallback exceeds a general command.
            let original = String(repeating: "한", count: 16_372) + "첫째 줄\r\n둘째 줄 🙂"
            var draft = original
            var sent = 0
            XCTAssertEqual(HvfKeyboardDraft.submit(&draft, to: session) { sent += 1 }, .acceptedForProcessing)
            XCTAssertEqual(draft, original)
            let command = try XCTUnwrap(fixture.commands().last)
            let words = command.split(separator: " ")
            XCTAssertEqual(words.first, "TEXTINPUT")
            XCTAssertEqual(words.last, "S")
            let id = try XCTUnwrap(words.dropFirst().first)
            XCTAssertTrue(session.sendKey("enter"))
            XCTAssertEqual(try fixture.commands().count, 2)

            let label = "TEXTINPUT \(id)"
            try fixture.appendLog("BVAGENT CMD \(label) exit=0\nBVTEXT_UNSUPPORTED \(id)\nBVAGENT END \(label)\n")
            session.poll()
            let commands = try fixture.commands()
            XCTAssertEqual(commands.count, 3)
            let request = try XCTUnwrap(session.legacyPaste.pending)
            XCTAssertEqual(commands.last, request.command)
            XCTAssertTrue(request.command.hasPrefix("CLIPPASTE "))
            XCTAssertTrue(request.command.hasSuffix(" " + Data(original.utf8).base64EncodedString()))
            XCTAssertNil(try fixture.bytes(fixture.input))
            XCTAssertEqual(sent, 0)

            let receipt = "BVAGENT CMD \(request.marker) exit=0\n\(request.marker)\nBVAGENT END \(request.marker)\n"
            try fixture.appendLog(receipt + receipt)
            session.poll()
            XCTAssertEqual(try fixture.bytes(fixture.input), Data("KEY ctrl+v\nKEY enter\n".utf8))
            XCTAssertEqual(sent, 1)
        }
    }

    func testMultilineDraftUsesOnePasteWhenAgentLacksQueuedDispatch() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            try fixture.negotiateOrderedInput(session)
            XCTAssertTrue(session.sendKey("enter"))
            let beforeDraft = try fixture.commands()
            let earlierKey = try XCTUnwrap(beforeDraft.last)
            let id = try XCTUnwrap(earlierKey.split(separator: " ").dropFirst().first)
            var draft = "첫 줄\r\n둘째 줄 🙂"
            let base64 = Data(draft.utf8).base64EncodedString()
            var sent = 0
            XCTAssertEqual(HvfKeyboardDraft.submit(&draft, to: session) { sent += 1 }, .acceptedForProcessing)
            XCTAssertTrue(session.sendKey("tab"))
            XCTAssertEqual(try fixture.commands(), beforeDraft)

            let label = "KEYINPUT \(id)"
            try fixture.appendLog("BVAGENT CMD \(label) exit=0\nBVINPUT_INSERTED \(id) 2\nBVAGENT END \(label)\n")
            session.poll()
            let request = try XCTUnwrap(session.legacyPaste.pending)
            XCTAssertTrue(request.command.hasPrefix("CLIPPASTE "))
            XCTAssertTrue(request.command.hasSuffix(" " + base64))
            XCTAssertEqual(try fixture.commands(), beforeDraft + [request.command])
            XCTAssertNil(try fixture.bytes(fixture.input))
            XCTAssertEqual(sent, 0)

            let receipt = "BVAGENT CMD \(request.marker) exit=0\n\(request.marker)\nBVAGENT END \(request.marker)\n"
            try fixture.appendLog(receipt + receipt)
            session.poll()
            XCTAssertEqual(try fixture.bytes(fixture.input), Data("KEY ctrl+v\nKEY tab\n".utf8))
            XCTAssertEqual(sent, 1)
        }
    }

    func testWindowFocusCancelsAPendingPasteButOtherCommandsKeepIt() throws {
        for (line, cancels) in [("WINFOCUS 43", true), ("WINRESTORE 43", true), ("WINMIN 43", true),
                                ("WINCLOSE 43", true), ("STARTAPP YXBw", true), ("OPENSHARE 5", true),
                                ("WINLIST", false), ("WINBOUNDS 43 0 0 500 400", false), ("STARTAPPS 5", false)] {
            let fixture = try HvfRuntimeKeyboardDraftFixture()
            defer { fixture.remove() }
            try fixture.withSession { session in
                try fixture.connect(session)
                let draft = session.keyboardDraft
                draft.text = "첫 번째 창"
                draft.submit(to: session)
                let marker = try XCTUnwrap(session.legacyPaste.pending?.marker)
                XCTAssertTrue(session.sendDisplayInput(.key("enter")))

                XCTAssertTrue(session.sendCtlAfterInput(line))
                XCTAssertEqual(try fixture.commands().last, line)
                try fixture.appendLog("BVAGENT CMD \(marker) exit=0\n\(marker)\nBVAGENT END \(marker)\n")
                session.poll()

                XCTAssertEqual(try fixture.bytes(fixture.input),
                               cancels ? nil : Data("KEY ctrl+v\nKEY enter\n".utf8), line)
                XCTAssertEqual(draft.text, cancels ? "첫 번째 창" : "", line)
                XCTAssertEqual(draft.unconfirmed != nil, cancels, line)
                XCTAssertNil(session.submittedKeyboardDraft, line)
            }
        }
    }

    /// The held WINFOCUS goes out in the same poll that turns the declined draft into a clipboard paste.
    func testWindowFocusHeldBehindADeclinedDraftCancelsItsPaste() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            try fixture.negotiateOrderedInput(session, text: ["QUEUED_DISPATCH", "FALLBACK"])
            let draft = session.keyboardDraft
            draft.text = "첫 줄\n둘째 줄"
            draft.submit(to: session)
            let id = try XCTUnwrap(fixture.commands().last?.split(separator: " ").dropFirst().first)
            XCTAssertTrue(session.sendKey("enter"))
            XCTAssertTrue(session.sendCtlAfterInput("WINFOCUS 43"))
            XCTAssertEqual(try fixture.commands().count, 2, "The focus waits for the draft's receipt")

            let label = "TEXTINPUT \(id)"
            try fixture.appendLog("BVAGENT CMD \(label) exit=0\nBVTEXT_UNSUPPORTED \(id)\nBVAGENT END \(label)\n")
            session.poll()
            let commands = try fixture.commands()
            XCTAssertEqual(commands.count, 4)
            XCTAssertEqual(commands.last, "WINFOCUS 43")
            let paste = commands[2].split(separator: " ")
            XCTAssertEqual(paste.first, "CLIPPASTE")
            let marker = "BVPASTE_READY \(paste[1])"
            try fixture.appendLog("BVAGENT CMD \(marker) exit=0\n\(marker)\nBVAGENT END \(marker)\n")
            session.poll()

            XCTAssertNil(try fixture.bytes(fixture.input))
            XCTAssertEqual(draft.text, "첫 줄\n둘째 줄")
            XCTAssertNotNil(draft.unconfirmed)
        }
    }

    func testDraftSentAfterAHeldWindowFocusStillPastes() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            try fixture.negotiateOrderedInput(session)
            XCTAssertTrue(session.sendKey("enter"))
            let id = try XCTUnwrap(fixture.commands().last?.split(separator: " ").dropFirst().first)
            XCTAssertTrue(session.sendCtlAfterInput("WINFOCUS 43"))
            let draft = session.keyboardDraft
            draft.text = "다음 창\n둘째 줄"
            draft.submit(to: session)

            let label = "KEYINPUT \(id)"
            try fixture.appendLog("BVAGENT CMD \(label) exit=0\nBVINPUT_INSERTED \(id) 2\nBVAGENT END \(label)\n")
            session.poll()
            let request = try XCTUnwrap(session.legacyPaste.pending)
            XCTAssertEqual(Array(try fixture.commands().suffix(2)), ["WINFOCUS 43", request.command])
            try fixture.appendLog("BVAGENT CMD \(request.marker) exit=0\n\(request.marker)\nBVAGENT END \(request.marker)\n")
            session.poll()

            XCTAssertEqual(try fixture.bytes(fixture.input), Data("KEY ctrl+v\n".utf8))
            XCTAssertEqual(draft.text, "")
        }
    }

    func testFullOrderedQueuePreservesRefusedDraftAndExistingCommandBytes() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            try fixture.negotiateOrderedInput(session)
            // Keys: typed text joins the unsent text before it and fills no slot (HvfOrderedInputQueue.Event.absorbing).
            for _ in 0..<HvfOrderedInputQueue.maximumEvents {
                XCTAssertTrue(session.sendDisplayInput(.key("enter")))
            }
            let commands = try fixture.commands()
            XCTAssertEqual(commands.count, 2, "Only the first ordered key is sent without a completion receipt")
            XCTAssertTrue(try XCTUnwrap(commands.last).hasPrefix("KEYINPUT "))
            let controlBefore = try fixture.bytes(fixture.control)
            var draft = "대기열이 가득 차도 남길 문장"
            let original = draft

            XCTAssertEqual(HvfKeyboardDraft.submit(&draft, to: session), .refused)

            XCTAssertEqual(draft, original)
            XCTAssertEqual(session.events.last, .unknown("ordered input refused: unavailable, full or changed ownership"))
            XCTAssertEqual(try fixture.bytes(fixture.control), controlBefore)
            XCTAssertNil(try fixture.bytes(fixture.input))
        }
    }

    func testTargetChangeKeepsAnUnsentOrderedDraft() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            try fixture.negotiateOrderedInput(session)
            XCTAssertTrue(session.sendKey("enter"))
            let beforeDraft = try fixture.commands()
            let keyRequest = try XCTUnwrap(beforeDraft.last)
            XCTAssertTrue(keyRequest.hasPrefix("KEYINPUT "))
            let keyID = try XCTUnwrap(keyRequest.split(separator: " ").dropFirst().first)
            let original = "순서대로 입력 🙂"
            var draft = original
            var completions = 0

            XCTAssertEqual(HvfKeyboardDraft.submit(&draft, to: session) { completions += 1 }, .acceptedForProcessing)
            XCTAssertEqual(draft, original)
            XCTAssertEqual(try fixture.commands(), beforeDraft, "Text waits behind the earlier key")

            session.cancelOrderedInputTarget()
            let label = "KEYINPUT \(keyID)"
            try fixture.appendLog("BVAGENT CMD \(label) exit=0\nBVINPUT_INSERTED \(keyID) 2\nBVAGENT END \(label)\n")
            session.poll()

            XCTAssertEqual(draft, original)
            XCTAssertEqual(completions, 0)
            XCTAssertEqual(try fixture.commands(), beforeDraft, "The old target's late receipt cannot send the draft")
            XCTAssertNil(try fixture.bytes(fixture.input))
        }
    }

    func testStoppedASCIIDraftStaysEditableUntilBootAcceptsHIDInput() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            var draft = ""
            XCTAssertEqual(HvfKeyboardDraft.submit(&draft, to: session), .refused)
            XCTAssertEqual(draft, "")
            XCTAssertTrue(session.events.isEmpty)
            XCTAssertNil(try fixture.bytes(fixture.control))
            XCTAssertNil(try fixture.bytes(fixture.input))

            draft = "hello"
            XCTAssertEqual(session.connectionState, .stopped)
            XCTAssertEqual(HvfKeyboardDraft.submit(&draft, to: session), .refused)
            XCTAssertEqual(draft, "hello")
            XCTAssertNil(session.submittedKeyboardDraft)
            XCTAssertNil(try fixture.bytes(fixture.input))
            XCTAssertNil(try fixture.bytes(fixture.control))

            // The sign-in screen can take HID keys before Guest Tools starts.
            session.connectionState = .booting
            XCTAssertEqual(HvfKeyboardDraft.submit(&draft, to: session), .legacyAttempted)
            XCTAssertEqual(draft, "")
            XCTAssertEqual(try fixture.bytes(fixture.input), Data("KEY text-hex:68656c6c6f\n".utf8))
            XCTAssertNil(try fixture.bytes(fixture.control))
        }
    }

    func testClipboardControlWriteFailureRetainsDraftAndOwnedDirectory() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            try fixture.connect(session)
            try FileManager.default.createDirectory(at: fixture.control, withIntermediateDirectories: true)
            var draft = "기록하지 못한 문장"
            let original = draft

            XCTAssertEqual(HvfKeyboardDraft.submit(&draft, to: session), .refused)

            XCTAssertEqual(draft, original)
            XCTAssertTrue(session.events.last?.displayText.contains("control command write failed:") == true)
            XCTAssertEqual(try fixture.control.resourceValues(forKeys: [.isDirectoryKey]).isDirectory, true)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fixture.control.path).isEmpty)
            XCTAssertNil(try fixture.bytes(fixture.input))
        }
    }

    func testFailedLegacyASCIIWriteRetainsDraftWithoutReplacingDirectory() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            session.connectionState = .booting
            try FileManager.default.createDirectory(at: fixture.input, withIntermediateDirectories: false)
            var draft = "legacy ASCII"

            XCTAssertEqual(HvfKeyboardDraft.submit(&draft, to: session), .refused)

            XCTAssertEqual(draft, "legacy ASCII", "Refused text must remain editable")
            XCTAssertTrue(session.events.last?.displayText.contains("live input write failed:") == true)
            XCTAssertEqual(try fixture.input.resourceValues(forKeys: [.isDirectoryKey]).isDirectory, true)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fixture.input.path).isEmpty)
            XCTAssertNil(try fixture.bytes(fixture.control))
        }
    }
}
