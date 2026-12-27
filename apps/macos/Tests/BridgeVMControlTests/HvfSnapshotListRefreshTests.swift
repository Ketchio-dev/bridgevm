import AppKit
import SwiftUI
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfSnapshotListRefreshTests: XCTestCase {
    func testSearchMatchesNamesAndIDsWithoutRetargetingCollidingRows() {
        let date = Date(timeIntervalSince1970: 0)
        let newest = HvfWindowsSnapshotStore.Entry(url: URL(fileURLWithPath: "/latest.snapshot"), date: date, name: "Café")
        let older = HvfWindowsSnapshotStore.Entry(url: URL(fileURLWithPath: "/19700101-000000.snapshot"), date: date, name: "Café", live: true)
        let unnamed = HvfWindowsSnapshotStore.Entry(url: URL(fileURLWithPath: "/legacy.snapshot"), date: date, name: nil)
        let entries = [newest, older, unnamed]
        var list = HvfWindowsSnapshotCard.SnapshotList()
        list.refresh(entries)
        list.query = "  CAFE "
        XCTAssertEqual(list.matches, [newest, older])
        list.query = "0101-000"
        XCTAssertEqual(list.matches, [older])
        XCTAssertEqual(list.identifier("restore", older), "bridgevm.runtime.snapshot.restore.\(older.id)")
        XCTAssertEqual(list.identifier("delete", older), "bridgevm.runtime.snapshot.delete.\(older.id)")
        let labels = HvfWindowsSnapshotCard.labelsForCollisions(in: list.entries ?? [])
        XCTAssertEqual(labels[older.id], "\(older.label) · \(older.id)")
        list.query = unnamed.id.uppercased()
        XCTAssertEqual(list.matches, [unnamed])
        list.query = "missing"
        XCTAssertTrue(list.matches.isEmpty)
        list.query = ""
        XCTAssertEqual(list.matches, entries)
        XCTAssertEqual(list.identifier("restore", newest), "bridgevm.runtime.snapshot.restore")
    }

    func testRefreshKeepsSearchUntilANewSnapshotAppears() {
        let existing = HvfWindowsSnapshotStore.Entry(url: URL(fileURLWithPath: "/latest.snapshot"), date: .now, name: "Before")
        let added = HvfWindowsSnapshotStore.Entry(url: URL(fileURLWithPath: "/20261112-120000.snapshot"), date: .now, name: "After")
        var list = HvfWindowsSnapshotCard.SnapshotList()
        list.refresh([existing])
        list.query = "Before"
        list.refresh([existing])
        XCTAssertEqual(list.query, "Before")
        list.refresh([added, existing])
        XCTAssertEqual(list.query, "")
        XCTAssertEqual(list.matches, [added, existing])
    }

    func testIdleGuidanceTracksRuntimeStateAndKeepsOperationFeedback() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        let saved = fixture.config()
        fixture.save(saved)
        let library = fixture.library()
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let card = HvfWindowsSnapshotCard(config: session.config, session: session)

        XCTAssertEqual(card.statusText, "Create a snapshot to save the Windows disk and boot settings.")
        session.connectionState = .booting
        XCTAssertEqual(card.statusText, "To create or restore a snapshot, shut down Windows and wait for other VM operations to finish.")
        session.connectionState = .stopped

        let work = try XCTUnwrap(session.snapshotModel.create { _ in nil })
        XCTAssertEqual(card.statusText, "Creating snapshot…")
        await work.value
        XCTAssertEqual(card.statusText, "Snapshot created")
        session.connectionState = .booting
        XCTAssertEqual(card.statusText, "To create or restore a snapshot, shut down Windows and wait for other VM operations to finish.",
                       "a start ends the last result")
        session.connectionState = .stopped
        await session.snapshotModel.create { _ in throw HvfWindowsSnapshotCommand.notStopped() }?.value
        XCTAssertEqual(card.statusText, "Shut down the VM and wait for other operations to finish before creating a snapshot.")
    }

    func testAnUnavailableSnapshotFolderIsNotAnEmptyList() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let library = fixture.library()
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let card = HvfWindowsSnapshotCard(config: session.config, session: session)
        let bundle = try XCTUnwrap(HvfDiskGrow.bundle(config: session.config))
        let offline = fixture.root.appendingPathComponent("offline")
        XCTAssertEqual(card.listEntries(bundle), [], "A new VM has no snapshots folder yet")
        try FileManager.default.moveItem(at: bundle, to: offline)
        XCTAssertNil(card.listEntries(bundle), "The drive isn't available")
        try FileManager.default.moveItem(at: offline, to: bundle)
        try Data().write(to: HvfWindowsSnapshotStore.directory(bundle: bundle))
        XCTAssertNil(card.listEntries(bundle), "A file in place of the snapshots folder cannot be listed")
    }

    func testRunningCardExplainsImmediateSnapshotRefusals() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        var saved = fixture.config()
        saved.dataDisks = ["data-1.raw"]
        fixture.save(saved)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        session.connectionState = .booting
        session.beginOwnedInputBoot()
        XCTAssertTrue(session.liveSnapshotAvailable)
        XCTAssertEqual(HvfWindowsSnapshotCard(config: session.config, session: session).statusText,
                       HvfLiveSnapshot.failedText("data disks"))
        session.config.virtioGpu3d = true
        XCTAssertEqual(HvfWindowsSnapshotCard(config: session.config, session: session).statusText,
                       HvfLiveSnapshot.failedText("3D graphics"))
        session.config.dataDisks = []
        session.config.virtioGpu3d = false
        session.handle(.unknown("BVGUESTTOOLS attached"))
        session.handle(.unknown(HvfGuestResetRecord.processRecreation))
        session.handle(.unknown("BVGUESTTOOLS attached"))
        session.handle(.unknown("BVINPUT open"))
        let card = HvfWindowsSnapshotCard(config: session.config, session: session)
        XCTAssertEqual(card.statusText, HvfLiveSnapshot.failedText("Guest Tools drive"))
        session.handle(.unknown("BVGUESTTOOLS failed: missing file"))
        XCTAssertFalse(card.statusText.contains("Guest Tools drive"))
    }

    func testDiscardWarningStaysAlongsideSnapshotFailures() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        XCTAssertNil(HvfWindowsSnapshotCard(config: session.config, session: session).discardWarning)
        session.config.rollback = true
        let card = HvfWindowsSnapshotCard(config: session.config, session: session)
        let warning = try XCTUnwrap(card.discardWarning)
        XCTAssertTrue(warning.contains("A snapshot taken afterward won’t include them"))
        await session.snapshotModel.create { _ in throw HvfWindowsSnapshotCommand.notStopped() }?.value
        XCTAssertTrue(card.statusText.contains("Shut down"))
        XCTAssertEqual(card.discardWarning, warning)
    }

    func testReopenedCardRefreshesWhenAnExistingSnapshotOperationFinishes() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        let saved = fixture.config()
        fixture.save(saved)
        let library = fixture.library()
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let (release, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        let work = try XCTUnwrap(session.snapshotModel.create { _ in
            for await _ in release { break }
            return nil
        })

        let probe = ReadProbe()
        var reopened = HvfWindowsSnapshotCard(config: session.config, session: session)
        reopened.listEntries = { probe.read($0) }
        let host = NSHostingView(rootView: reopened.environment(\.controlActiveState, .inactive))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 360),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        try await waitForReads(1, probe: probe, host: host)
        continuation.finish()
        await work.value
        try await waitForReads(2, probe: probe, host: host)
    }

    func testReturningToSettingsLoadsExternalChangesWithoutReadingForSessionEvents() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        let saved = fixture.config()
        fixture.save(saved)
        let library = fixture.library()
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let bundle = try XCTUnwrap(HvfDiskGrow.bundle(config: session.config))
        let snapshot = HvfWindowsSnapshotStore.directory(bundle: bundle).appendingPathComponent("latest.snapshot")
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: snapshot.appendingPathComponent("manifest.json"))
        let probe = ReadProbe()
        var card = HvfWindowsSnapshotCard(config: session.config, session: session)
        card.listEntries = { probe.read($0) }
        let host = NSHostingView(rootView: card.environment(\.controlActiveState, .inactive))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 360),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        try await waitForReads(1, probe: probe, host: host)
        XCTAssertEqual(probe.names, [["latest.snapshot"]])

        session.append(.unknown("fixture guest status"))
        await FirstRunOptionalRecoveryFixture.settle(host)
        XCTAssertEqual(probe.names.count, 1)

        try "External checkpoint".write(to: HvfWindowsSnapshotStore.nameFile(snapshot),
                                          atomically: true, encoding: .utf8)
        host.rootView = card.environment(\.controlActiveState, .key)
        try await waitForReads(2, probe: probe, host: host)
        XCTAssertEqual(probe.names, [["latest.snapshot"], ["External checkpoint"]])
    }

    /// Settings can be open in the library and over the VM window at once: one press, one announcement.
    func testAResultIsSaidOnceForEachPressWithTwoCardsOpen() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        let saved = fixture.config()
        fixture.save(saved)
        let library = fixture.library()
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved)), model = session.snapshotModel
        let entry = HvfWindowsSnapshotStore.Entry(url: URL(fileURLWithPath: "/latest.snapshot"), date: .now, name: "Before")
        var spoken: [String] = []
        let post = HvfNoticeAnnouncement.post
        HvfNoticeAnnouncement.post = { spoken.append($0) }
        defer { HvfNoticeAnnouncement.post = post }
        func enhanced(_ on: Bool) {
            _ = NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"),
                                             with: on as NSNumber, with: "AXEnhancedUserInterface")
        }
        enhanced(true)
        defer { enhanced(false) }
        var card = HvfWindowsSnapshotCard(config: session.config, session: session)
        card.listEntries = { _ in [entry] }
        let windows = (0..<2).map { _ in
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 360),
                                  styleMask: [.titled], backing: .buffered, defer: true)
            window.contentView = NSHostingView(rootView: card.environment(\.controlActiveState, .inactive))
            return window
        }
        defer { windows.forEach { $0.contentView = nil } }
        let host = try XCTUnwrap(windows[0].contentView)
        for action in ["create", "create", "verify"] {
            let id = "bridgevm.runtime.snapshot." + action
            for _ in 0..<200 where element(id, in: host) == nil { try await settle(windows) }
            let button = try XCTUnwrap(element(id, in: host), id)
            spoken = []
            _ = button.perform(NSSelectorFromString("accessibilityPerformPress"))
            XCTAssertTrue(model.busy, id)
            for _ in 0..<500 where model.busy { try await settle(windows) }
            for _ in 0..<5 { try await settle(windows) }
            XCTAssertTrue(model.failed, "\(id): the fixture has no snapshot helper")
            XCTAssertEqual(spoken, [try XCTUnwrap(model.status)], id)
        }

        // The display's strip says a menu snapshot.
        spoken = []
        await model.create { _ in nil }?.value
        for _ in 0..<5 { try await settle(windows) }
        XCTAssertEqual(spoken, [])
    }

    private func settle(_ windows: [NSWindow]) async throws {
        windows.forEach { $0.contentView?.layoutSubtreeIfNeeded() }
        try await Task.sleep(for: .milliseconds(10))
    }

    private func element(_ id: String, in root: NSObject) -> NSObject? {
        func get(_ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return root.responds(to: selector) ? root.perform(selector)?.takeUnretainedValue() : nil
        }
        if get("accessibilityIdentifier") as? String == id { return root }
        return (get("accessibilityChildren") as? [Any] ?? []).lazy.compactMap { $0 as? NSObject }
            .compactMap { self.element(id, in: $0) }.first
    }

    private func waitForReads(_ count: Int, probe: ReadProbe, host: NSView) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while probe.names.count < count, ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(probe.names.count, count)
    }
}

private final class ReadProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var observed: [[String]] = []
    var names: [[String]] { lock.withLock { observed } }

    func read(_ bundle: URL) -> [HvfWindowsSnapshotStore.Entry] {
        XCTAssertFalse(Thread.isMainThread)
        let entries = HvfWindowsSnapshotStore.list(bundle: bundle)
        lock.withLock { observed.append(entries.map { $0.name ?? $0.id }) }
        return entries
    }
}
