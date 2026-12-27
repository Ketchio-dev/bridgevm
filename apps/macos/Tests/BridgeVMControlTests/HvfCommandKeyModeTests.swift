import AppKit
import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfCommandKeyModeTests: XCTestCase {
    /// Mac-like is the default; only the user's saved choice makes Command the Windows key.
    func testCommandKeyIsMacLikeUntilTheUserSavesWindowsKey() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        XCTAssertEqual(session.config.commandKeyMode, .mac, "An absent key is Mac-like")
        XCTAssertEqual(session.keyMapping.commandKey, .mac)
        XCTAssertTrue(session.keyMapping.modifierChords)

        XCTAssertTrue(session.applyCommandKeyMode(.windows) == (.windows, nil))
        let latest = library.latestConfiguration(for: saved)
        XCTAssertEqual(latest.commandKeyMode, "windows")
        XCTAssertEqual(session.config.commandKeyMode, .windows, "the stopped session adopts the saved mode")
        let launch = try XCTUnwrap(HvfEngineConfig.libraryVM(latest, rootURL: library.rootURL,
            e2eHostDiagnosticStopAdmitted: library.e2eHostDiagnosticStopAdmitted))
        XCTAssertEqual(launch.commandKeyMode, .windows)

        // Mac-like again restores the never-touched registration.
        XCTAssertTrue(session.applyCommandKeyMode(.mac) == (.mac, nil))
        XCTAssertNil(library.latestConfiguration(for: saved).commandKeyMode)
        XCTAssertEqual(HvfCommandKeyMode(saved: "hand-edited"), .mac)
    }

    /// Many Windows apps redo with Ctrl+Y only. Linux apps redo with Ctrl+Shift+Z, and so may a few Windows ones:
    /// Control+Shift+Z still sends it.
    func testCommandShiftZRedoesInWindows() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        func sent(_ flags: NSEvent.ModifierFlags, _ characters: String) throws -> HvfHostKeyCommand {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: 0, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 0x06))
            return HvfHostKeyCommand.resolve(event: event, mapping: session.keyMapping)
        }
        for z in ["Z", "z", "ㅋ"] { // ㅋ: a Korean input source
            XCTAssertEqual(try sent([.command, .shift], z), .key("ctrl+y"), z)
            XCTAssertEqual(try sent([.command, .shift, .capsLock], z), .key("ctrl+y"), z)
            XCTAssertEqual(try sent([.control, .shift], z), .key("ctrl+shift+z"), z)
            XCTAssertEqual(try sent(.command, z), .key("ctrl+z"), z)
            XCTAssertEqual(try sent([.command, .option, .shift], z), .key("ctrl+alt+shift+z"), z)
            XCTAssertEqual(try sent([.command, .control, .shift], z), .key("ctrl+shift+z"), z)
        }
        session.config.commandKeyMode = .windows
        XCTAssertEqual(try sent([.command, .shift], "Z"), .key("win+shift+z"))
        session.config.commandKeyMode = .mac
        session.config.linuxGuest = true
        XCTAssertEqual(try sent([.command, .shift], "Z"), .key("ctrl+shift+z"))
    }

    /// The mode only changes how the app maps keys, so it changes while Windows runs: at once for the
    /// display, and in vm.json once the VM stops (a running VM keeps the registration it started with).
    func testAModeChosenWhileWindowsRunsAppliesAtOnceAndIsSavedAtStop() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        session.connectionState = .booting
        XCTAssertFalse(session.libraryPreferencesEditable)
        XCTAssertTrue(session.applyCommandKeyMode(.windows) == (.windows, nil))
        session.config.commandKeyMode = .windows // what the picker's binding does with the result
        XCTAssertEqual(session.keyMapping.commandKey, .windows, "applies to the running VM at once")
        XCTAssertNil(library.latestConfiguration(for: saved).commandKeyMode, "vm.json waits for the stop")
        session.connectionState = .stopped
        session.markStopped()
        XCTAssertEqual(library.latestConfiguration(for: saved).commandKeyMode, "windows")
        XCTAssertNil(HvfHostSettingLiveSave.pending[saved.slug])
    }

    /// Guest Tools reports a German sign-in keyboard while Windows runs. The next start types with it before Guest Tools
    /// is there; a later report of a US one forgets it.
    func testTheReportedWindowsKeyboardIsRememberedForTheNextSignIn() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        for (report, kept) in [(" y-z z-y", " y-z z-y" as String?), (" ", nil)] {
            session.connectionState = .booting
            session.rememberGuestKeyboard(lines: ["| BVINPUT_LAYOUT 1 " + Data(report.utf8).base64EncodedString()])
            session.connectionState = .stopped
            session.markStopped()
            XCTAssertEqual(library.latestConfiguration(for: saved).windowsKeyboard, kept)
            XCTAssertEqual(session.config.libraryContext?.config.windowsKeyboard, kept)
        }
        XCTAssertNil(HvfHostSettingLiveSave.pending[saved.slug])
    }

    /// A mode chosen while Windows ran whose save at the stop failed is shown, and a choice made later
    /// while stopped replaces it: the old change can't come back at the next stop.
    func testAFailedSaveAtStopIsShownAndALaterChoiceReplacesIt() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        session.connectionState = .booting
        XCTAssertTrue(session.applyCommandKeyMode(.windows) == (.windows, nil))
        session.connectionState = .stopped
        let failure = HvfHostSettingLiveSave.saveIfStopped(session,
            publish: { _, _ in .notPublished(CocoaError(.fileWriteOutOfSpace)) })
        XCTAssertNotNil(failure)
        XCTAssertEqual(session.hostSettingsSaveMessage, failure, "the dashboard says the choice isn't saved")
        XCTAssertNotNil(HvfHostSettingLiveSave.pending[saved.slug], "it waits for another try")

        XCTAssertTrue(session.applyCommandKeyMode(.mac) == (.mac, nil))
        XCTAssertNil(HvfHostSettingLiveSave.pending[saved.slug], "the newer choice replaces it")
        XCTAssertNil(session.hostSettingsSaveMessage)
        session.markStopped()
        XCTAssertNil(library.latestConfiguration(for: saved).commandKeyMode, "Mac-like stays")
    }

    /// The legacy route (the VMM shipped with the app) takes a bare tap and a Command chord; the line
    /// it gets is the Windows key or the Ctrl chord the mode names. A Command chord stays a tap; Option+S is held
    /// from its key-down (HvfKeyHoldTests).
    func testDisplayKeysAndTapsReachTheLegacyRouteByMode() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("command-key-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        for (mode, expected) in [(HvfCommandKeyMode.mac, "KEY ctrl+c\nKEY win\nKEY down:alt+s\n"),
                                 (.windows, "KEY win+c\nKEY win\nKEY down:alt+s\n")] {
            var config = HvfEngineConfig(targetDiskPath: "synthetic-disk", uefiVarsPath: "synthetic-vars",
                evidenceDir: root.appendingPathComponent(mode.rawValue).path, watchdogMs: nil, ramMiB: 6144, smpCpus: 4,
                clipboardSync: true, shareHostDir: nil, shareGuestDir: nil, virtioNet: false, virtioGpu3d: false,
                nvmeBufferedIO: false, ctlFilePath: root.appendingPathComponent("agent.ctl").path)
            config.commandKeyMode = mode
            try FileManager.default.createDirectory(atPath: config.evidenceDir, withIntermediateDirectories: false)
            let session = HvfEngineSession(config: config, repoRoot: root) { _ in false }
            for (flags, characters, keyCode) in [(NSEvent.ModifierFlags.command, "c", UInt16(0x08)), (.option, "s", 0x01)] {
                let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                    timestamp: 0, windowNumber: 0, context: nil, characters: characters,
                    charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode))
                XCTAssertTrue(HvfFramebufferKeyInput.send(event, to: session))
                if flags == .command { HvfFramebufferKeyInput.sendTap("win", to: session) }
            }
            XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: config.evidenceDir).appendingPathComponent("input.ctl")),
                           expected, mode.rawValue)
        }
    }
}
