import Dispatch
import Observation
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfRuntimeSessionStoreTests: XCTestCase {
    private typealias Fixture = HvfRuntimeSessionStoreFixture

    // Inspect constructed values. Never render, assume private SwiftUI field names, or descend class graphs.
    private func values<T>(_ type: T.Type, in value: Any) -> [T] {
        if let result = value as? T { return [result] }
        let mirror = Mirror(reflecting: value)
        guard mirror.displayStyle != .class else { return [] }
        return mirror.children.flatMap { values(type, in: $0.value) }
    }

    private func runtime(in library: LibraryModel, fixture: Fixture) throws -> HvfEngineView {
        let body = LibraryDetailView(library: library).body
        let view = try XCTUnwrap(values(HvfEngineView.self, in: body).first)
        XCTAssertTrue(values(ObjectIdentifier.self, in: body).contains(ObjectIdentifier(view.session)))
        XCTAssertTrue(values(HvfWindowsInstallView.self, in: body).isEmpty)
        return view
    }

    func testRenderingAStoppedRowObservesTheFirstSessionWithoutCreatingOne() throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let config = fixture.config()
        fixture.save(config)
        let library = fixture.library()
        let row = LibraryWorkspaceRow(library: library, config: config,
            model: library.model(for: config), selected: false)
        let inserted = DispatchSemaphore(value: 0)
        withObservationTracking {
            _ = row.body
        } onChange: {
            inserted.signal()
        }
        XCTAssertTrue(fixture.runtimeConfigs.isEmpty)
        XCTAssertEqual(inserted.wait(timeout: .now()), .timedOut)

        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: config))
        XCTAssertEqual(inserted.wait(timeout: .now()), .success, "Creating the first session must invalidate the mounted row")
        XCTAssertTrue(library.hvfRuntimeSessions.existingSession(for: config) === session)
        var replacement = config
        replacement.bundlePath += "-replacement"
        XCTAssertNil(library.hvfRuntimeSessions.existingSession(for: replacement))
        session.connectionState = .booting
        XCTAssertTrue(library.hvfRuntimeSessions.existingSession(for: replacement) === session)
    }

    func testActualDetailKeepsActiveSessionAcrossNavigationAndReload() throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let first = fixture.config("first"), second = fixture.config("second")
        fixture.save(first); fixture.save(second)
        let library = fixture.library()
        library.selectedID = first.slug
        let original = try runtime(in: library, fixture: fixture).session
        original.connectionState = .connected(host: "fixture")
        original.events = [.unknown("retained event")]
        original.keyboardDraft.text = "한 줄\nsecond"
        library.selectedID = second.slug
        let other = try runtime(in: library, fixture: fixture).session
        XCTAssertFalse(other === original)
        XCTAssertTrue(other.keyboardDraft.text.isEmpty)
        library.reload()
        library.selectedID = first.slug
        let restored = try runtime(in: library, fixture: fixture).session
        XCTAssertTrue(restored === original)
        XCTAssertEqual(restored.keyboardDraft.text, "한 줄\nsecond")
        XCTAssertEqual(restored.events, [.unknown("retained event")])
        XCTAssertEqual(fixture.runtimeConfigs.count, 2)
        XCTAssertEqual(fixture.installCount, 0)
    }

    func testAllNonstoppedStatesKeepRuntimeRouteAfterMetadataChanges() throws {
        for state in [HvfConnectionState.booting, .connected(host: "fixture"), .stopping, .timedOut] {
            let fixture = try Fixture()
            defer { fixture.clean() }
            let original = fixture.config()
            fixture.save(original)
            let library = fixture.library()
            let session = try runtime(in: library, fixture: fixture).session
            session.connectionState = state
            var changed = original
            changed.installPending = true
            changed.bundlePath = fixture.root.appendingPathComponent("replacement").path
            for backend in ["hvf-engine", "fast-vz"] {
                changed.backendKind = backend
                fixture.save(changed)
                library.reload()
                XCTAssertTrue(try runtime(in: library, fixture: fixture).session === session, "\(state) / \(backend)")
                XCTAssertEqual(session.connectionState, state)
                XCTAssertEqual(session.config.libraryContext?.config, original)
                XCTAssertEqual(fixture.runtimeConfigs.count, 1)
                XCTAssertEqual(fixture.installCount, 0)
            }
        }
    }

    func testStoppedReplacementChangesActualChildIdentityAndUsesLibraryRoot() throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        var config = fixture.config()
        fixture.save(config)
        let library = fixture.library()
        let original = try runtime(in: library, fixture: fixture).session
        original.keyboardDraft.text = "old registration"
        config.bundlePath = fixture.root.appendingPathComponent("replacement").path
        config.cpuCount = 8
        fixture.save(config)
        library.reload()
        XCTAssertEqual(fixture.runtimeConfigs.count, 1, "Replacement is lazy")
        let replacement = try runtime(in: library, fixture: fixture).session
        XCTAssertFalse(replacement === original)
        XCTAssertTrue(replacement.keyboardDraft.text.isEmpty)
        XCTAssertEqual(replacement.config.smpCpus, 8)
        XCTAssertEqual(replacement.config.uefiVarsPath, config.bundlePath + "/metadata/hvf-vars.fd")
        XCTAssertEqual(replacement.config.libraryContext?.rootURL, fixture.root)
        XCTAssertEqual(fixture.runtimeConfigs.count, 2)
    }

    func testUnchangedRegistrationPreservesAcceptedOptionsAndEvents() throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        fixture.save(fixture.config())
        let library = fixture.library()
        let session = try runtime(in: library, fixture: fixture).session
        var accepted = session.config
        accepted.ramMiB = 8192
        accepted.clipboardSync = false
        XCTAssertTrue(session.acceptStartConfiguration(accepted))
        session.events = [.unknown("stopped event")]
        library.reload()
        XCTAssertTrue(try runtime(in: library, fixture: fixture).session === session)
        XCTAssertEqual(session.config, accepted)
        XCTAssertEqual(session.events, [.unknown("stopped event")])
        XCTAssertEqual(fixture.runtimeConfigs.count, 1)
    }

    func testRemovedStoppedEntryIsPrunedAndRemovedActiveEntryIsRetained() throws {
        for state in [HvfConnectionState.stopped, .timedOut] {
            let fixture = try Fixture()
            defer { fixture.clean() }
            let config = fixture.config()
            fixture.save(config)
            let library = fixture.library()
            let session = try runtime(in: library, fixture: fixture).session
            session.connectionState = state
            try fixture.removeRegistration(config)
            library.reload()
            XCTAssertTrue(library.vms.isEmpty) // Retention does not restore a removed sidebar row.
            if state != .stopped {
                XCTAssertTrue(library.hvfRuntimeSession(for: config) === session)
                session.connectionState = .stopped
                library.reload()
            }
            fixture.save(config)
            library.reload()
            library.selectedID = config.slug
            XCTAssertFalse(try runtime(in: library, fixture: fixture).session === session)
        }
    }

    func testStoppedPendingOrOtherBackendEntriesArePruned() async throws {
        for becomesPending in [true, false] {
            let fixture = try Fixture()
            defer { fixture.clean() }
            var config = fixture.config()
            fixture.save(config)
            let library = fixture.library()
            let session = try runtime(in: library, fixture: fixture).session
            config.installPending = becomesPending
            config.backendKind = becomesPending ? "hvf-engine" : "fast-vz"
            fixture.save(config)
            library.reload()
            let body = LibraryDetailView(library: library).body
            XCTAssertTrue(values(HvfEngineView.self, in: body).isEmpty)
            XCTAssertEqual(values(HvfWindowsInstallView.self, in: body).count, becomesPending ? 1 : 0)
            config.installPending = false
            config.backendKind = "hvf-engine"
            fixture.save(config)
            library.reload()
            XCTAssertFalse(try runtime(in: library, fixture: fixture).session === session)
        }
    }

    func testExperimentalVMAndLibraryInstancesOwnIndependentSessions() throws {
        let first = try Fixture(), second = try Fixture()
        defer { first.clean(); second.clean() }
        first.save(first.config("experimental")); second.save(second.config("experimental"))
        let library = first.library(), sameRoot = first.library(), otherRoot = second.library()
        let vm = try runtime(in: library, fixture: first).session
        XCTAssertFalse(try runtime(in: sameRoot, fixture: first).session === vm)
        let other = try runtime(in: otherRoot, fixture: second).session
        XCTAssertFalse(other === vm)
        XCTAssertEqual(other.config.libraryContext?.rootURL, second.root)
        library.selectedID = LibraryModel.hvfEngineSelectionID
        let body = LibraryDetailView(library: library).body
        let experimental = try XCTUnwrap(values(HvfEngineView.self, in: body).first).session
        XCTAssertFalse(experimental === vm)
        experimental.config.ramMiB = 8192
        library.reload()
        let recreated = LibraryDetailView(library: library).body
        XCTAssertTrue(try XCTUnwrap(values(HvfEngineView.self, in: recreated).first).session === experimental)
        XCTAssertEqual(experimental.config.ramMiB, 8192)
    }

    func testLibraryRetainsSessionAfterDetailAndDisplaySurfaceValuesAreReleased() throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        fixture.save(fixture.config())
        var library: LibraryModel? = fixture.library()
        var view: HvfEngineView? = try runtime(in: XCTUnwrap(library), fixture: fixture)
        let observed = WeakReference(view?.session)
        observed.object?.connectionState = .booting
        view = nil
        XCTAssertNotNil(observed.object)
        var surface: HvfLiveDisplaySurface? = HvfLiveDisplaySurface(session: try XCTUnwrap(observed.object))
        XCTAssertTrue(surface?.session === observed.object)
        surface = nil
        XCTAssertNotNil(observed.object)
        library = nil
        XCTAssertNil(observed.object)
    }

    func testRunningRetiredEngineModelDefersMetadataThenNextDetailUsesLatestWithoutReload() throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        var original = fixture.config()
        original.backendKind = "fast-vz"
        fixture.save(original)
        let library = fixture.library()
        let model = try XCTUnwrap(library.selectedModel)
        model.running = true // A process is still observed on the old registration's disk.
        var changed = original
        changed.backendKind = "hvf-engine"
        changed.bundlePath = fixture.root.appendingPathComponent("replacement").path
        fixture.save(changed)
        library.reload()
        let busyBody = LibraryDetailView(library: library).body
        XCTAssertTrue(values(HvfEngineView.self, in: busyBody).isEmpty)
        XCTAssertEqual(values(LibraryUnavailableRuntimeDetail.self, in: busyBody).count, 1)
        XCTAssertEqual(library.selectedDetail?.config, original)
        XCTAssertEqual(fixture.runtimeConfigs.count, 0)
        model.running = false
        XCTAssertEqual(library.selectedModel?.config, original, "The control cache is still stale")
        XCTAssertEqual(try runtime(in: library, fixture: fixture).session.config.libraryContext?.config, changed)
        XCTAssertEqual(library.selectedDetail?.config, changed)
        XCTAssertTrue(library.selectedDetail?.model === model)
    }

    func testActiveInstallStillOwnsActualDetailAfterReadyMetadataAppears() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        var config = fixture.config()
        config.installPending = true
        fixture.save(config)
        let library = fixture.library()
        let body = LibraryDetailView(library: library).body
        let install = try XCTUnwrap(values(HvfWindowsInstallView.self, in: body).first).session
        await install.start()?.value // Injected scheduler retains the work without executing it.
        config.installPending = false
        fixture.save(config)
        library.reload()
        let recreated = LibraryDetailView(library: library).body
        XCTAssertTrue(try XCTUnwrap(values(HvfWindowsInstallView.self, in: recreated).first).session === install)
        XCTAssertTrue(values(HvfEngineView.self, in: recreated).isEmpty)
        XCTAssertEqual(fixture.runtimeConfigs.count, 0)
        XCTAssertEqual(fixture.installCount, 1)
        XCTAssertEqual(fixture.installJobs.count, 1)
    }
}
