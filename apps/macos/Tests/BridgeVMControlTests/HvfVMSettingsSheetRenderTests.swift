import AppKit
import SwiftUI
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfVMSettingsSheetRenderTests: XCTestCase {
    func testSearchFindsSectionsBySettingAndKeepsShortcutsAvailable() async throws {
        typealias Destination = HvfVMSettingsSheet.Destination
        XCTAssertEqual(Destination.matches(" RAM "), [.hardware])
        XCTAssertEqual(Destination.matches("Use Defaults"), [.hardware])
        XCTAssertEqual(Destination.matches("background"), [.general])
        XCTAssertEqual(Destination.matches(ControlDisplayCloseChoice.background.title), [.general])
        XCTAssertTrue(Destination.matches("3D").isEmpty)
        XCTAssertEqual(Destination.matches("3D graphics", displayTerms: "3D graphics"), [.display])
        XCTAssertEqual(Destination.matches("Install Display Driver"), [.display])
        XCTAssertEqual(Destination.matches("Startup resolution"), [.display])
        XCTAssertEqual(Destination.matches("Enable networking"), [.network])
        XCTAssertEqual(Destination.matches("Discard changes at shutdown"), [.disk])
        XCTAssertEqual(Destination.matches("Print to Mac"), [.sharing])
        XCTAssertEqual(Destination.matches("Command key"), [.input])
        XCTAssertEqual(Destination.matches("port FORWARD"), [.network])
        XCTAssertEqual(Destination.matches("disk"), [.hardware, .disk])
        XCTAssertTrue(Destination.matches("not a setting").isEmpty)

        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        let config = fixture.config()
        fixture.save(config)
        let library = fixture.library()
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: config))
        let host = NSHostingView(rootView: HvfVMSettingsSheet(session: session))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 720),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        await FirstRunOptionalRecoveryFixture.settle(host)
        let search = try XCTUnwrap(FirstRunOptionalRecoveryFixture.fields(host).first {
            $0.placeholderString == "Search settings"
        })
        let find = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: 0, context: nil, characters: "f", charactersIgnoringModifiers: "f",
            isARepeat: false, keyCode: 3))
        XCTAssertTrue(host.performKeyEquivalent(with: find) || window.performKeyEquivalent(with: find))
        await FirstRunOptionalRecoveryFixture.settle(host)
        XCTAssertTrue(search.currentEditor() != nil && search.currentEditor() === window.firstResponder)
        FirstRunOptionalRecoveryFixture.edit(search, to: "restore")
        await FirstRunOptionalRecoveryFixture.settle(host)
        let deadline = ContinuousClock.now + .seconds(2)
        func snapshotVisible() -> Bool {
            FirstRunOptionalRecoveryFixture.fields(host).contains {
                $0.placeholderString == "Snapshot name (optional)" && !$0.visibleRect.isEmpty
            }
        }
        while !snapshotVisible() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertTrue(snapshotVisible())
        let general = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: 0, context: nil, characters: "1", charactersIgnoringModifiers: "1",
            isARepeat: false, keyCode: 18))
        XCTAssertTrue(host.performKeyEquivalent(with: general) || window.performKeyEquivalent(with: general))
        let returnDeadline = ContinuousClock.now + .seconds(2)
        while snapshotVisible() && ContinuousClock.now < returnDeadline {
            try await Task.sleep(for: .milliseconds(10))
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertFalse(snapshotVisible())
    }

    func testSnapshotShortcutRevealsNameFieldInTheNormalSheet() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        let config = fixture.config()
        fixture.save(config)
        let library = fixture.library()
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: config))
        let host = NSHostingView(rootView: HvfVMSettingsSheet(session: session))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 720),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        await FirstRunOptionalRecoveryFixture.settle(host)

        func nameFieldIsVisible() -> Bool {
            FirstRunOptionalRecoveryFixture.fields(host).contains { field in
                field.placeholderString == "Snapshot name (optional)" && !field.visibleRect.isEmpty
            }
        }
        XCTAssertFalse(nameFieldIsVisible())
        let jump = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: 0, context: nil, characters: "5", charactersIgnoringModifiers: "5",
            isARepeat: false, keyCode: 23))
        XCTAssertTrue(host.performKeyEquivalent(with: jump) || window.performKeyEquivalent(with: jump))
        let deadline = ContinuousClock.now + .seconds(2)
        while !nameFieldIsVisible() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertTrue(nameFieldIsVisible())
    }

    func testOpenSharingFieldFollowsAnotherSettingsSave() async throws {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        var saved = f.config()
        saved.sharedFolderHostPath = f.root.appendingPathComponent("Before").path
        saved.sharedFolderGuestPath = "C:\\share"
        f.save(saved)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        var sheet = HvfVMSettingsSheet(session: session)
        sheet.captureHeight = 2400
        let host = NSHostingView(rootView: sheet)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 2400),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        await FirstRunOptionalRecoveryFixture.settle(host)

        func shownHost() -> String? {
            FirstRunOptionalRecoveryFixture.fields(host).first { $0.stringValue.hasPrefix(f.root.path + "/") }?.stringValue
        }
        func waitForHost(_ expected: String?, line: UInt = #line) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            while shownHost() != expected && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
                host.layoutSubtreeIfNeeded()
            }
            XCTAssertEqual(shownHost(), expected, line: line)
        }
        try await waitForHost(saved.sharedFolderHostPath)
        let other = HvfVMSettingsDraft(session: session)
        let newHost = f.root.appendingPathComponent("After").path
        other.host = newHost
        XCTAssertTrue(other.finish())
        try await waitForHost(newHost)
    }

    func testOpenPortForwardFieldFollowsAnotherSettingsSave() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        var saved = fixture.config()
        saved.portForwards = "8080:80, 3390:3389"
        fixture.save(saved)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        var sheet = HvfVMSettingsSheet(session: session)
        sheet.captureHeight = 2400
        let host = NSHostingView(rootView: sheet)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 2400),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        await FirstRunOptionalRecoveryFixture.settle(host)

        func portField() -> NSTextField? {
            FirstRunOptionalRecoveryFixture.fields(host).first { $0.placeholderString == "8080:80, 3390:3389" }
        }
        XCTAssertEqual(try XCTUnwrap(portField()).stringValue, saved.portForwards)
        let other = HvfVMSettingsDraft(session: session)
        other.forwards = "3390:3389"
        XCTAssertTrue(other.finish())
        let deadline = ContinuousClock.now + .seconds(2)
        while portField()?.stringValue != other.forwards && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertEqual(portField()?.stringValue, "3390:3389", "An unedited sheet must show the current rules")
    }

    func testOffscreenSettingsCaptures() async throws {
        guard let output = ProcessInfo.processInfo.environment["BRIDGEVM_SETTINGS_SHEET_OUTPUT"] else {
            throw XCTSkip("Opt-in offscreen settings capture")
        }
        // Reuse the existing capture helper; no window, app launch, or guest is needed.
        NSApplication.shared.setActivationPolicy(.prohibited)
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        var saved = fixture.config()
        saved.virtioDisplayDriverInstalled = true
        saved.networkEnabled = true
        fixture.save(saved)
        let library = fixture.library()
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        // Synthetic owned files make the real disk-size row available. This helper only reports
        // a size; it cannot grow a disk, start a guest, or touch operator media.
        for path in [session.config.targetDiskPath, session.config.uefiVarsPath] {
            try FileManager.default.createDirectory(at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: URL(fileURLWithPath: path))
        }
        let helper = fixture.root.appendingPathComponent("target/release/examples/snapshot_pair_cli")
        try FileManager.default.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n[ \"$1\" = size ] || exit 1\necho 'disk_bytes 68719476736'\n".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let capture = try HvfAppUICapture(output: URL(fileURLWithPath: output, isDirectory: true))
        for running in [false, true] {
            session.connectionState = running ? .booting : .stopped
            var sheet = HvfVMSettingsSheet(session: session)
            sheet.captureHeight = 2400
            let host = NSHostingView(rootView: sheet.environment(\.colorScheme, .light).background(Color.white))
            host.frame = NSRect(x: 0, y: 0, width: 680, height: 2400)
            host.appearance = NSAppearance(named: .aqua)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds: 500_000_000)
            try capture.capture(host, name: running ? "settings-running" : "settings-stopped")
        }
        session.connectionState = .stopped
        // Capture the actual advanced content without its attach/readiness onAppear actions.
        let advanced = NSHostingView(rootView: HvfEngineView(session: session).content
            .environment(\.colorScheme, .light).background(Color.white))
        advanced.frame = NSRect(x: 0, y: 0, width: 1000, height: 2600)
        advanced.appearance = NSAppearance(named: .aqua)
        advanced.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds: 500_000_000)
        try capture.capture(advanced, name: "advanced-after-move")
    }
}
