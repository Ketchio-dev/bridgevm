import SwiftUI
import XCTest
@testable import BridgeVMControl

@MainActor
final class LibraryPinsTests: XCTestCase {
    func testPinsPersistPerLibraryWithoutChangingRegistrationsSelectionOrStartup() throws {
        let suite = "library-pins-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let f = try HvfRuntimeSessionStoreFixture(); defer { f.clean() }
        let other = try HvfRuntimeSessionStoreFixture(); defer { other.clean() }
        var first = f.config("amber"), second = f.config("blue")
        first.startWithBridgeVM = true
        second.startWithBridgeVM = true
        f.save(first); f.save(second)
        let registration = f.root.appendingPathComponent("blue/vm.json")
        let original = try Data(contentsOf: registration)
        let library = f.library()
        library.pinDefaults = defaults
        let list = LibraryWorkspaceList(library: library, query: .constant(""))
        XCTAssertEqual(list.matchingVMs(pinned: library.pinnedSlugs), [first, second])

        library.setPinned(true, for: second)
        XCTAssertEqual(list.matchingVMs(pinned: library.pinnedSlugs), [second, first])
        XCTAssertEqual(library.selectedID, first.slug)
        XCTAssertEqual(library.vms, [first, second])
        XCTAssertEqual(ControlAutoStart.selection(library.vms, optionHeld: false), [first, second])
        XCTAssertEqual(try Data(contentsOf: registration), original)
        let otherLibrary = other.library()
        otherLibrary.pinDefaults = defaults
        XCTAssertTrue(otherLibrary.pinnedSlugs.isEmpty)

        let reopened = f.library()
        reopened.pinDefaults = defaults
        XCTAssertEqual(reopened.selectedID, first.slug)
        XCTAssertEqual(reopened.pinnedSlugs, [second.slug])
        reopened.setPinned(false, for: second)
        XCTAssertEqual(list.matchingVMs(pinned: library.pinnedSlugs), [first, second])
        XCTAssertTrue(library.cachedControlModels.isEmpty)
        XCTAssertTrue(f.runtimeConfigs.isEmpty)
        XCTAssertEqual(f.installCount, 0)
    }

    func testDeletingAVMDoesNotPinTheNextVMWithTheSameID() async throws {
        let suite = "library-delete-pin-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let f = try HvfRuntimeSessionStoreFixture(); defer { f.clean() }
        let config = f.config("test-" + UUID().uuidString.lowercased())
        f.save(config)
        var pending: LibraryActionJob?
        let library = LibraryModel(rootURL: f.root, migrateLegacy: false,
            actionScheduler: { pending = $0 }, deletionOperation: { config, root, _ in
                LibraryDeletionResult(outcome: LibraryDeletionReferences.delete(config, rootURL: root) ? .deleted : .failed)
            }, startsModelsAutomatically: false)
        library.pinDefaults = defaults
        library.setPinned(true, for: config)
        let appPins = HvfGuestStartApps.pinsKey(root: f.root, slug: config.slug)
        defaults.set(["demo.calculator": "Calculator"], forKey: appPins)
        library.confirmDeletion(config)
        let job = try XCTUnwrap(pending)
        pending = nil
        await job()
        XCTAssertTrue(library.vms.isEmpty)
        f.save(config)
        library.reload()
        XCTAssertEqual(library.vms.first?.slug, config.slug)
        XCTAssertTrue(library.pinnedSlugs.isEmpty)
        XCTAssertNil(defaults.object(forKey: appPins))
    }

    func testPinsFollowARenamedVMThroughResortingAndARestoredRegistration() throws {
        let suite = "library-rename-pin-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let f = try HvfRuntimeSessionStoreFixture(); defer { f.clean() }
        let amber = f.config("amber"), blue = f.config("blue"), cyan = f.config("cyan")
        for config in [amber, blue, cyan] { f.save(config) }
        let library = f.library(probe: HvfClipboardSyncProbe())
        library.pinDefaults = defaults
        library.setPinned(true, for: blue)
        library.setPinned(true, for: cyan)
        func listed() -> [String] {
            LibraryWorkspaceList(library: library, query: .constant(""))
                .matchingVMs(pinned: library.pinnedSlugs).map(\.slug)
        }
        XCTAssertEqual(listed(), ["blue", "cyan", "amber"])

        let draft = HvfVMSettingsDraft(session: try XCTUnwrap(library.hvfRuntimeDetailSession(for: blue)))
        draft.name = "Zebra"
        XCTAssertTrue(draft.finish())
        XCTAssertEqual(library.vms.map(\.name), ["amber", "cyan", "Zebra"])
        XCTAssertEqual(listed(), ["cyan", "blue", "amber"], "Pins stay on top, sorted by the new name")

        // The library tells users to restore an unreadable vm.json, so its pin must wait for it.
        let registration = f.registration(blue)
        let saved = try Data(contentsOf: registration)
        try Data("{".utf8).write(to: registration)
        library.reload()
        XCTAssertEqual(listed(), ["cyan", "amber"])
        try saved.write(to: registration)
        library.reload()
        XCTAssertEqual(listed(), ["cyan", "blue", "amber"])
    }

    func testAPinnedVMStaysPinnedAfterMovingToAnotherFolder() async throws {
        let suite = "library-move-pin-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let f = try LibraryMoveSelectionFixture()
        f.library.pinDefaults = defaults
        f.library.setPinned(true, for: f.source)
        try f.admit()
        try await f.finish()
        try f.assertMoved()
        XCTAssertEqual(f.library.pinnedSlugs, [f.source.slug])
        let list = LibraryWorkspaceList(library: f.library, query: .constant(""))
        XCTAssertEqual(list.matchingVMs(pinned: f.library.pinnedSlugs).map(\.slug), [f.source.slug, f.other.slug])
    }

    func testPinsPreserveOrderWithinSearchResultsAndDistinguishEqualNames() throws {
        let f = try HvfRuntimeSessionStoreFixture(); defer { f.clean() }
        var a = f.config("a"), b = f.config("b"), c = f.config("c"), d = f.config("lab-d")
        a.name = "Lab"; b.name = "Lab"; c.displayName = "Lab C"; d.name = "Other"
        let library = f.library()
        library.vms = [a, b, c, d, f.config("hidden")]
        var query = "  lab \n"
        let list = LibraryWorkspaceList(library: library, query: Binding(get: { query }, set: { query = $0 }))
        let pins: Set<String> = [d.slug, b.slug, "hidden", "missing"]
        XCTAssertEqual(list.matchingVMs(pinned: pins), [b, d, a, c])
        XCTAssertEqual(query, "  lab \n")
        XCTAssertEqual(list.matchingVMs(pinned: []), [a, b, c, d])
    }
}
