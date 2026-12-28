import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class ControlAutoStartTests: XCTestCase {
    func testOnlyStoppedStartableVMIsEligible() throws {
        let f = try HvfOwnedRuntimeFixture(); defer { f.clean() }
        let root = f.root.appendingPathComponent("library")
        var saved = VMConfig(id: "windows", name: "Windows", displayName: "Windows", backendKind: "hvf-engine",
            bootMode: "windows-hvf", bundlePath: f.root.appendingPathComponent("bundle").path,
            runnerPath: "", launchSpecPath: "", handoffPath: "", sshKeyPath: "", sshUser: "",
            leasesPath: "", guestName: "windows", displayWidth: 1280, displayHeight: 800)
        saved.startWithBridgeVM = true
        let session = f.session()
        let library = LibraryModel(rootURL: root, migrateLegacy: false, runtimeSessionFactory: { _ in session }, startsModelsAutomatically: false)
        library.vms = [saved]
        XCTAssertTrue(ControlAutoStart.isStartable(saved, library: library), "Stopped and ready VM starts")
        var pending = saved; pending.installPending = true
        XCTAssertFalse(ControlAutoStart.isStartable(pending, library: library), "Install pending is skipped")
        try FileManager.default.removeItem(atPath: session.config.targetDiskPath)
        XCTAssertTrue(ControlAutoStart.isStartable(saved, library: library), "A missing disk is left to the start, which says why")
        try Data([0]).write(to: URL(fileURLWithPath: session.config.targetDiskPath))
        f.existingRuntime = true
        XCTAssertFalse(ControlAutoStart.isStartable(saved, library: library), "Surviving runner is skipped")
        f.existingRuntime = false
        session.connectionState = .booting
        XCTAssertFalse(ControlAutoStart.isStartable(saved, library: library), "Active session is skipped")
        session.connectionState = .stopped
    }
    func testSelectionAndOptionKeySkip() throws {
        let f = try LibraryDashboardNavigationFixture(); defer { f.clean() }
        var on = try XCTUnwrap(f.library.vms.first), off = on, installing = on
        on.startWithBridgeVM = true
        off.startWithBridgeVM = false
        installing.startWithBridgeVM = true; installing.installPending = true
        XCTAssertEqual(ControlAutoStart.selection([off, on, installing], optionHeld: false), [on])
        XCTAssertEqual(ControlAutoStart.selection([on], optionHeld: true), [])
    }
    func testSequentialOrderingAndFailureDoesNotSkipNextVM() async throws {
        let f = try LibraryDashboardNavigationFixture(); defer { f.clean() }
        var first = try XCTUnwrap(f.library.vms.first), second = first
        first.startWithBridgeVM = true; second.startWithBridgeVM = true
        first.id = "first"; second.id = "second"
        var events: [String] = []
        await ControlAutoStart.run([first, second], optionHeld: false, start: { config in
            events.append("begin-" + config.slug)
            await Task.yield()
            if config.slug == "first" { throw CocoaError(.fileReadUnknown) }
            events.append("end-" + config.slug)
        }, failed: { config, _ in events.append("failed-" + config.slug) })
        XCTAssertEqual(events, ["begin-first", "failed-first", "begin-second", "end-second"])
    }
    func testQueuedStartRefusalsNameTheRightGuest() async throws {
        let f = try HvfRuntimeWorkAdmissionFixture(); defer { f.clean() }
        let wasQuitting = ControlDisplayClose.quitting
        ControlDisplayClose.quitting = false; defer { ControlDisplayClose.quitting = wasQuitting }
        var windows = f.config("a"), linux = f.config("b")
        windows.startWithBridgeVM = true; linux.startWithBridgeVM = true
        linux.bootMode = HvfLinuxGuest.bootMode
        f.save(windows); f.save(linux)
        let library = f.library()
        // The second VM should still reach start admission for resume after the first is refused.
        let state = HvfSuspend.stateURL(bundlePath: linux.bundlePath)
        try FileManager.default.createDirectory(at: state.deletingLastPathComponent(), withIntermediateDirectories: true)
        let memory = Data("saved".utf8)
        try memory.write(to: state)
        let suspended = try XCTUnwrap(library.hvfRuntimeDetailSession(for: linux))
        XCTAssertTrue(suspended.isSuspended)
        suspended.openSettingsSheets.insert(ObjectIdentifier(self))
        try XCTUnwrap(library.hvfRuntimeDetailSession(for: windows)).openSettingsSheets.insert(ObjectIdentifier(self))

        await ControlAutoStart.launch(library, optionHeld: true)
        XCTAssertTrue(library.cachedControlModels.isEmpty)
        await ControlAutoStart.launch(library, optionHeld: false)
        XCTAssertEqual(library.model(for: windows).statusNote, "Close Settings before starting Windows.")
        XCTAssertEqual(library.model(for: linux).statusNote, "Close Settings before starting Linux.")
        XCTAssertEqual(try Data(contentsOf: state), memory)
    }
    func testRegistrationRoundTripAndMissingAndUnknownFields() throws {
        let f = try LibraryDashboardNavigationFixture(); defer { f.clean() }
        var config = try XCTUnwrap(f.library.vms.first)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as? [String: Any])
        object["futurePreference"] = true
        XCTAssertNil(try JSONDecoder().decode(VMConfig.self, from: JSONSerialization.data(withJSONObject: object)).startWithBridgeVM)
        config.startWithBridgeVM = true
        XCTAssertEqual(try JSONDecoder().decode(VMConfig.self, from: JSONEncoder().encode(config)).startWithBridgeVM, true)
    }
    /// A VM deleted while auto-start waits on an earlier one (a microphone or Keychain prompt) is skipped: no
    /// "settings changed on disk" error, no session or model for it.
    func testAVMDeletedWhileAutoStartRunsIsSkippedWithoutAnError() async throws {
        let f = try HvfRuntimeWorkAdmissionFixture(); defer { f.clean() }
        ControlDisplayClose.quitting = false
        var a = f.config("a"), b = f.config("b")
        a.startWithBridgeVM = true; b.startWithBridgeVM = true
        f.save(a); f.save(b)
        final class Box { var library: LibraryModel? }
        let box = Box(), aSlug = a.slug, bDir = f.registration(b).deletingLastPathComponent()
        var deleted = false
        let library = LibraryModel(rootURL: f.root, migrateLegacy: false,
            runtimeSessionFactory: { f.makeRuntime($0) }, startsModelsAutomatically: false,
            modelFactory: { config in
                // While A's outcome is reported (it stands in for A's pending start), the user deletes B.
                if config.slug == aSlug, !deleted, let library = box.library {
                    deleted = true
                    try? FileManager.default.removeItem(at: bDir); library.reload()
                }
                return ControlModel(config: config, backend: f.backend(config), startsAutomatically: false)
            })
        box.library = library
        try XCTUnwrap(library.hvfRuntimeDetailSession(for: a)).openSettingsSheets.insert(ObjectIdentifier(box))
        XCTAssertEqual(library.vms.map(\.slug), [a.slug, b.slug])

        await ControlAutoStart.launch(library, optionHeld: false)

        XCTAssertTrue(deleted)
        XCTAssertEqual(library.vms.map(\.slug), [a.slug])
        XCTAssertNil(library.operationError)
        XCTAssertNil(library.hvfRuntimeSessions.existingRecord(slug: b.slug))
        XCTAssertNil(library.cachedControlModels[b.slug])
    }
}
