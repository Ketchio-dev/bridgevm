import Foundation
import XCTest
@testable import BridgeVMControl

final class HvfWindowInventoryControllerTests: XCTestCase {
    @MainActor
    func testSessionDispatchPublishesCompleteInventoryAndClearsOnRestart() throws {
        try withSession(service: true) { session, root in
            let model = HvfWindowInventoryController(session: session)
            XCTAssertTrue(model.refresh())
            XCTAssertTrue(model.isLoading)
            let control = root.appendingPathComponent("agent.ctl")
            let command = try String(contentsOf: control, encoding: .utf8).trimmingCharacters(in: .newlines)
            // The taskbar, listed while Windows shows it (bar=1), is no open window.
            try append("BVAGENT \(command) WIN 42 7 0 0 640 480 QQ==\n"
                + "BVAGENT \(command) WIN 65730 7 0 752 1280 48 QQ== pop=1 bar=1\n", root: root)
            model.poll()
            XCTAssertTrue(model.records.isEmpty)
            try append("BVAGENT \(command) WINEND\n", root: root)
            model.poll()
            XCTAssertEqual(model.records.map(\.id), ["42"])
            XCTAssertEqual(model.status, "1 open window.")
            XCTAssertFalse(model.isLoading)
            XCTAssertTrue(model.refresh())
            let next = try XCTUnwrap(String(contentsOf: control, encoding: .utf8).split(separator: "\n").last)
            try append("BVAGENT \(next) WIN 43 7 0 0 640 480 QQ==\n"
                + "BVAGENT \(next) WINEND\nBVAGENT READY host=restart t=3\n", root: root)
            model.poll()
            XCTAssertTrue(model.records.isEmpty)
            XCTAssertFalse(model.isLoading)
            XCTAssertEqual(model.status, "Windows restarted. Choose Refresh to reload the list.")
            model.stop()
        }
    }

    /// A bad reply says what to do in plain words; the error's case name stays out of the panel.
    @MainActor
    func testUnreadableReplyShowsAPlainMessage() throws {
        try withSession(service: true) { session, root in
            let model = HvfWindowInventoryController(session: session)
            XCTAssertTrue(model.refresh())
            let control = root.appendingPathComponent("agent.ctl")
            let command = try String(contentsOf: control, encoding: .utf8).trimmingCharacters(in: .newlines)
            try append("BVAGENT \(command) WIN not-a-record\n", root: root)
            model.poll()
            XCTAssertTrue(model.records.isEmpty)
            XCTAssertFalse(model.isLoading)
            XCTAssertEqual(model.status, "Couldn’t get the window list from Windows. Choose Refresh to try again.")
            model.stop()
        }
    }

    @MainActor
    func testUnstartedServiceCannotQueueInventory() throws {
        try withSession(service: false) { session, root in
            let model = HvfWindowInventoryController(session: session)
            XCTAssertFalse(model.refresh())
            XCTAssertFalse(model.isLoading)
            XCTAssertTrue(model.records.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("agent.ctl").path))
        }
    }

    @MainActor
    private func inventory(_ rig: HvfAppWindowsRig.Rig) throws -> HvfWindowInventoryController {
        let model = HvfWindowInventoryController(session: rig.session)
        XCTAssertTrue(model.refresh())
        try rig.answer([("42", -32000, -32000, 160, 28, "Document"), ("43", 0, 0, 640, 480, "Document"),
                        ("44", 0, 0, 100, 100, "Menu")], foreground: "43", tokens: ["42": "min=1", "44": "pop=1"])
        model.poll()
        XCTAssertEqual(model.records.count, 3)
        return model
    }

    @MainActor
    func testRestoreOnceAndWaitForOnlyThisWindowInFront() throws {
        let rig = try HvfAppWindowsRig.Rig(); defer { rig.clean() }
        let model = try inventory(rig)
        let target = try XCTUnwrap(model.records.first)
        XCTAssertFalse(model.bringToFront(try XCTUnwrap(model.records.first(where: \.isForeground))), "Already in front")
        XCTAssertFalse(model.bringToFront(try XCTUnwrap(model.records.first(where: \.isPopup))), "Guest Tools rejects pop-ups")
        XCTAssertEqual(rig.agent, rig.lists)
        XCTAssertTrue(model.bringToFront(target))
        let command = try XCTUnwrap(rig.agent.last)
        let prefix = "WINRESTORE focus:42:7:"
        XCTAssertTrue(command.hasPrefix(prefix))
        let id = String(command.dropFirst(prefix.count))
        XCTAssertEqual(try XCTUnwrap(UUID(uuidString: id)).uuidString.lowercased(), id)
        XCTAssertFalse(model.bringToFront(target))
        XCTAssertFalse(model.refresh())
        try rig.log("BVAGENT \(prefix)\(UUID()) -> OK WINRESTORE\n")
        model.poll()
        XCTAssertEqual(rig.lists.count, 1, "A different request's OK does not start confirmation")
        try rig.log("BVAGENT \(command) -> OK WINRESTORE\r\n")
        model.poll()
        XCTAssertTrue(model.isLoading)
        XCTAssertFalse(model.didFocus)
        XCTAssertEqual(rig.lists.count, 2)
        let row = ("42", 0, 0, 640, 480, "Document")
        try rig.answer([row], foreground: "42", tokens: ["42": "min=1"])
        model.poll()
        XCTAssertFalse(model.didFocus)
        try rig.answer([row, ("43", 0, 0, 500, 500, "Other")], foreground: "42", tokens: ["43": "fg=1"])
        model.poll()
        XCTAssertFalse(model.didFocus)
        try rig.answer([row], foreground: "42")
        model.poll()
        XCTAssertTrue(model.didFocus)
        XCTAssertFalse(model.isLoading)
        XCTAssertEqual(model.records.first?.isMinimized, false)
        XCTAssertEqual(rig.agent.filter { !$0.hasPrefix("WINLIST ") }, [command])
    }

    @MainActor
    func testReusedHandleNeitherConfirmsNorRetargetsASelection() throws {
        let rig = try HvfAppWindowsRig.Rig(); defer { rig.clean() }
        let model = try inventory(rig)
        let target = try XCTUnwrap(model.records.first)
        XCTAssertTrue(model.bringToFront(target))
        let command = try XCTUnwrap(rig.agent.last)
        try rig.log("BVAGENT \(command) -> OK WINRESTORE\n")
        model.poll()
        let list = try XCTUnwrap(rig.lists.last)
        try rig.log("BVAGENT \(list) WIN 42 8 0 0 640 480 QQ== fg=1\nBVAGENT \(list) WINEND\n")
        model.poll()
        XCTAssertFalse(model.didFocus)
        XCTAssertEqual(model.status, HvfWindowInventoryController.unconfirmed)
        XCTAssertEqual(model.records.first?.processID, 8)
        XCTAssertFalse(model.bringToFront(target))
        XCTAssertEqual(rig.agent.filter { $0.hasPrefix("WINRESTORE") }, [command])
    }

    @MainActor
    func testOldToolsRejectionTimeoutAndResetNeverRetryOrConfirm() throws {
        for reply in ["error", "command", "timeout", "reset"] {
            let rig = try HvfAppWindowsRig.Rig(); defer { rig.clean() }
            let model = try inventory(rig)
            XCTAssertTrue(model.bringToFront(try XCTUnwrap(model.records.first)))
            let command = try XCTUnwrap(rig.agent.last)
            switch reply {
            case "error": try rig.log("BVAGENT \(command) -> ERR WINRESTORE\n")
            case "command": try rig.log("BVAGENT CMD \(command) exit=1\nBVAGENT END \(command)\n")
            case "timeout": rig.clock += 31
            default: try rig.log("BVAGENT \(command) -> OK WINRESTORE\nPSCI SYSTEM_RESET: reboot 1/8\nBVAGENT SERVICE start t=2\n")
            }
            model.poll()
            XCTAssertFalse(model.isLoading, reply)
            XCTAssertFalse(model.didFocus, reply)
            XCTAssertTrue(model.status.contains("confirm"), model.status)
            try rig.log("BVAGENT \(command) -> OK WINRESTORE\n")
            model.poll()
            XCTAssertEqual(rig.lists.count, 1, reply)
            XCTAssertEqual(rig.agent.filter { $0.hasPrefix("WINRESTORE") }, [command], reply)
        }
    }

    @MainActor
    func testNeverDispatchToAChangedOrUnavailableGuest() throws {
        for change in ["restarted", "paused", "asleep", "disconnected", "boot", "changed", "backlog"] {
            let rig = try HvfAppWindowsRig.Rig(); defer { rig.clean() }
            let model = try inventory(rig)
            let target = try XCTUnwrap(model.records.first)
            let session = rig.session
            switch change {
            case "restarted": try append("BVAGENT re-READY host=test t=3\n", root: rig.root)
            case "paused": session.pause = .paused
            case "asleep": session.guestAsleep = true
            case "disconnected": session.connectionState = .stopped
            case "boot": session.guestBoot += 1
            case "changed": session.config.ctlFilePath = rig.root.appendingPathComponent("other.ctl").path
            default: try append(String(repeating: "x", count: 1_048_576) + "\nBVAGENT re-READY host=test t=3\n", root: rig.root)
            }
            XCTAssertFalse(model.bringToFront(target), change)
            XCTAssertTrue(model.records.isEmpty, change)
            XCTAssertFalse(FileManager.default.fileExists(atPath: rig.root.appendingPathComponent("other.ctl").path))
            XCTAssertFalse(rig.agent.contains { $0.hasPrefix("WINRESTORE") }, change)
        }
    }

    @MainActor
    func testFocusDoesNotOvertakeInputOrLingerAfterClose() throws {
        let rig = try HvfAppWindowsRig.Rig(); defer { rig.clean() }
        try rig.readyOrderedInput()
        let model = try inventory(rig)
        let target = try XCTUnwrap(model.records.first)
        rig.session.legacyPaste.pending = HvfClipboardPaste(base64: "QQ==", now: rig.session.guestNow())
        XCTAssertFalse(model.bringToFront(target))
        rig.session.legacyPaste.pending = nil
        rig.session.sendText("abc")
        let typed = try XCTUnwrap(rig.agent.last)
        XCTAssertTrue(typed.hasPrefix("TEXTINPUT "))
        XCTAssertFalse(model.bringToFront(target))
        model.stop()
        try rig.inserted(typed, text: "abc")
        XCTAssertFalse(rig.agent.contains { $0.hasPrefix("WINRESTORE") })
    }

    @MainActor
    private func withSession(service: Bool, body: (HvfEngineSession, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = HvfEngineConfig(
            targetDiskPath: "target", uefiVarsPath: "vars", evidenceDir: root.path,
            watchdogMs: nil, ramMiB: 6144, smpCpus: 4, clipboardSync: true,
            shareHostDir: nil, shareGuestDir: nil, virtioNet: true, virtioGpu3d: false,
            nvmeBufferedIO: true, ctlFilePath: root.appendingPathComponent("agent.ctl").path
        )
        try ("BVAGENT READY host=test t=1\n" + (service ? "BVAGENT SERVICE start t=2\n" : "")).write(
            to: root.appendingPathComponent("run.log"), atomically: true, encoding: .utf8)
        let session = HvfEngineSession(config: config, repoRoot: root) { _ in true }
        XCTAssertTrue(session.attachToRunningVM())
        try body(session, root)
    }

    private func append(_ text: String, root: URL) throws {
        let handle = try FileHandle(forWritingTo: root.appendingPathComponent("run.log"))
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }
}
