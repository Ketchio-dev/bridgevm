import XCTest
@testable import BridgeVMControl

private final class PaletteEffectBackend: VMBackend {
    var calls = 0
    func isRunning() -> Bool { calls += 1; return false }
}

private final class PalettePinDefaults: UserDefaults {
    private var pins: [String]?
    override func stringArray(forKey defaultName: String) -> [String]? { pins }
    override func set(_ value: Any?, forKey defaultName: String) { pins = value as? [String] }
    override func removeObject(forKey defaultName: String) { pins = nil }
}

@MainActor
final class HvfRuntimePaletteTests: XCTestCase {
    @MainActor
    private final class Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("runtime-palette-" + UUID().uuidString)
        let backend = PaletteEffectBackend()
        let validator = HvfWindowsInstallValidationProbe()
        let queue = HvfWindowsInstallPipelineQueue()
        var modelCreations = 0, runtimeCreations = 0, installCreations = 0, processLookups = 0
        var creations: [Int] { [modelCreations, runtimeCreations, installCreations] }

        func config(kind: String = "hvf-engine", pending: Bool = false) -> VMConfig {
            VMConfig(id: "windows", name: "Windows", displayName: "Windows", backendKind: kind,
                bootMode: "windows-hvf", bundlePath: root.appendingPathComponent("bundle").path,
                runnerPath: "", launchSpecPath: "", handoffPath: "", sshKeyPath: "", sshUser: "",
                leasesPath: "", guestName: "windows", displayWidth: 1280, displayHeight: 720,
                installPending: pending)
        }

        func save(_ config: VMConfig) {
            XCTAssertTrue(VMLibrary.save(config, rootURL: root))
            let request = HvfWindowsInstallRequest(isoPath: root.appendingPathComponent("absent.iso").path, diskGiB: 64)
            XCTAssertTrue(request.save(bundlePath: config.bundlePath))
        }

        func library() -> LibraryModel {
            LibraryModel(rootURL: root, migrateLegacy: false, installSessionFactory: { plan in
                self.installCreations += 1
                return HvfWindowsInstallSession(plan: plan, validate: { [probe = self.validator] in
                    probe.validate($0)
                }, schedule: self.queue.enqueue)
            }, runtimeSessionFactory: { config in
                self.runtimeCreations += 1
                return HvfEngineSession(config: config, repoRoot: self.root,
                    processIsRunning: { _ in self.processLookups += 1; return false })
            }, modelFactory: { config in
                self.modelCreations += 1
                return ControlModel(config: config, backend: self.backend, startsAutomatically: false)
            })
        }

        func clean() {
            XCTAssertEqual(backend.calls, 0)
            XCTAssertEqual(processLookups, 0)
            queue.discard() // Captured install pipeline closures are never executed.
            try? FileManager.default.removeItem(at: root)
        }
    }

    /// A VM selection lists only its Start, Open Display and Shut Down (`runtime`), and listing creates no owner.
    /// Going to the VM is the palette's own Go to <VM>.
    private func assertCommands(_ library: LibraryModel, fixture: Fixture, slug: String, runtime: [String] = []) {
        let before = fixture.creations
        XCTAssertEqual(library.selectedID, slug)
        XCTAssertEqual(library.selectedPaletteCommands(dismiss: {}).map(\.title), runtime)
        XCTAssertEqual(fixture.creations, before, "Listing a retained control surface must not create another owner")
        XCTAssertEqual(fixture.backend.calls, 0)
        XCTAssertEqual(fixture.processLookups, 0)
    }

    /// The Advanced Controls selection keeps its navigation command: no Go to lists it.
    private func assertAdvancedNavigation(_ library: LibraryModel, fixture: Fixture) {
        let slug = LibraryModel.hvfEngineSelectionID
        let before = fixture.creations
        var dismissals = 0
        XCTAssertEqual(library.selectedID, slug)
        let commands = library.selectedPaletteCommands(dismiss: { dismissals += 1 })
        let title = "Open Controls for Advanced Controls"
        XCTAssertEqual(commands.map(\.title), [title])
        XCTAssertEqual(fixture.creations, before, "Listing a retained control surface must not create another owner")
        guard let command = commands.last, command.title == title else { return }
        XCTAssertEqual(command.subtitle, "View startup, shutdown and installation controls")
        XCTAssertEqual(command.systemImage, "desktopcomputer")
        library.selectedID = "a-different-selection"

        command.action()

        XCTAssertEqual(library.selectedID, slug, "Navigation restores the selection captured when the command was built")
        XCTAssertEqual(dismissals, 1)
        XCTAssertEqual(fixture.creations, before)
        XCTAssertEqual(fixture.backend.calls, 0)
        XCTAssertEqual(fixture.processLookups, 0)
    }

    func testPaletteOpensSettingsOnlyForTheCurrentVMWithoutStartingIt() throws {
        let fixture = Fixture(); defer { fixture.clean() }
        let vm = fixture.config()
        fixture.save(vm)
        let library = fixture.library()
        library.selectedID = vm.slug
        var opened: [HvfVMSettingsSheet.Destination] = [], dismissed = 0
        let palette = CommandPaletteView(library: library, openSettings: { target, section in
            XCTAssertEqual(target, vm)
            opened.append(section)
        }, createAction: { XCTFail("Unexpected creation") })
        func sections() -> [PaletteCommand] {
            palette.commands(dismiss: { dismissed += 1 }, reveal: { _ in XCTFail("Unexpected reveal") })
                .filter { $0.id.hasPrefix("settings.") }
        }
        XCTAssertEqual(sections().map(\.title), HvfVMSettingsSheet.Destination.allCases.map { "Settings › \($0.title)" })
        let snapshots = try XCTUnwrap(sections().first { $0.title == "Settings › Snapshots" })
        snapshots.action()
        XCTAssertEqual(opened, [.snapshots])
        library.selectedID = nil
        snapshots.action()
        XCTAssertTrue(sections().isEmpty)
        library.selectedID = vm.slug
        library.vms = [fixture.config(pending: true)]
        snapshots.action()
        XCTAssertTrue(sections().isEmpty)
        XCTAssertEqual(dismissed, 1)
        XCTAssertEqual(fixture.creations, [0, 0, 0])
    }

    func testPaletteKeepsPinnedAppsWhenWindowsIsRunningAndIgnoresAnEarlierBoot() throws {
        let f = Fixture()
        defer { f.clean() }
        let vm = f.config()
        f.save(vm)
        let library = f.library()
        let suite = "running-pins-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        library.pinDefaults = defaults
        defer { defaults.removePersistentDomain(forName: suite) }
        library.selectedID = vm.slug
        defaults.set(["demo.notes": "메모장"], forKey: HvfGuestStartApps.pinsKey(root: f.root, slug: vm.slug))
        let palette = CommandPaletteView(library: library, createAction: {})
        func pin() -> PaletteCommand? {
            palette.commands(dismiss: { XCTFail("Stale choice") }, reveal: { _ in })
                .first { $0.title == "Open 메모장" }
        }
        let start = try XCTUnwrap(pin())
        let session = try XCTUnwrap(library.hvfRuntimeSession(for: vm))
        session.handle(.ready(host: "WIN startapps", tMs: 1))
        session.handle(.serviceStart(tMs: 2))
        start.action()
        let running = try XCTUnwrap(pin())
        XCTAssertEqual(running.subtitle, "In Windows")
        session.pauseReported("BVPAUSE paused")
        XCTAssertNil(pin())
        session.pauseReported("BVPAUSE resumed")
        session.guestBootChanged()
        session.handle(.ready(host: "WIN startapps", tMs: 1))
        session.handle(.serviceStart(tMs: 2))
        running.action()
        XCTAssertNotNil(pin())
        XCTAssertEqual(f.creations, [0, 1, 0])
    }

    func testSearchFindsPinsInAnotherVMWithTheSameNameWithoutStartingIt() throws {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        let home = f.config("home")
        var work = f.config("work")
        work.name = home.name
        f.save(home)
        f.save(work)
        let library = f.library()
        let suite = "find-pins-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        library.pinDefaults = defaults
        defer { defaults.removePersistentDomain(forName: suite) }
        library.selectedID = home.slug
        for vm in [home, work] {
            defaults.set(["demo.cafe": "Café"], forKey: HvfGuestStartApps.pinsKey(root: f.root, slug: vm.slug))
        }
        let palette = CommandPaletteView(library: library, createAction: {})
        func pins(_ search: String) -> [PaletteCommand] {
            palette.commands(dismiss: { XCTFail("Stale choice") }, reveal: { _ in }, search: search)
                .filter { $0.title == "Open Café" }
        }
        XCTAssertEqual(pins("").count, 1)
        let found = pins("cafe")
        XCTAssertEqual(found.map(\.subtitle), ["Start home · home", "Start home · work"])
        XCTAssertEqual(Set(found.map(\.id)).count, 2)
        let choice = try XCTUnwrap(found.last)
        library.vms.removeAll { $0.slug == work.slug }
        choice.action()
        XCTAssertTrue(f.runtimeConfigs.isEmpty)
    }

    func testPaletteListsPinsForTheSelectedVMWithoutStartingIt() throws {
        let fixture = Fixture(); defer { fixture.clean() }
        let vm = fixture.config()
        fixture.save(vm)
        let library = fixture.library()
        let suite = "pin-palette-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        library.pinDefaults = defaults
        library.selectedID = vm.slug
        let key = HvfGuestStartApps.pinsKey(root: fixture.root, slug: vm.slug)
        defaults.set(["demo.notepad": "메모장"], forKey: key)
        let palette = CommandPaletteView(library: library, createAction: {})
        func choice() -> PaletteCommand? {
            palette.commands(dismiss: { XCTFail("A stale choice must leave the palette open") }, reveal: { _ in })
                .first { $0.title == "Open 메모장" }
        }
        let command = try XCTUnwrap(choice())
        XCTAssertEqual(command.subtitle, "Start Windows")
        library.selectedID = nil
        command.action()
        XCTAssertNil(choice())
        library.selectedID = vm.slug
        defaults.removeObject(forKey: key)
        command.action()
        XCTAssertNil(choice())
        XCTAssertEqual(fixture.creations, [0, 0, 0])
    }

    func testPalettePinsAndRevealsOnlyTheSelectedVMAndOrdersGoToLikeTheSidebar() throws {
        let fixture = Fixture()
        defer { fixture.clean() }
        let vm = fixture.config(pending: true)
        fixture.save(vm)
        let library = fixture.library()
        library.pinDefaults = PalettePinDefaults()
        var other = vm
        other.id = "other"
        library.vms.insert(other, at: 0)
        library.selectedID = vm.slug
        var dismissals = 0, revealed: [URL] = []
        let palette = CommandPaletteView(library: library, showDashboard: { XCTFail("Unexpected navigation") }, createAction: {})
        func commands() -> [PaletteCommand] {
            palette.commands(dismiss: { dismissals += 1 }, reveal: { revealed += $0 })
        }
        let initial = commands()
        let pin = try XCTUnwrap(initial.first { $0.title == "Pin to Top" })
        let finder = try XCTUnwrap(initial.first { $0.title == "Show in Finder" })
        XCTAssertEqual(pin.subtitle, "Windows · windows")
        XCTAssertEqual(finder.subtitle, pin.subtitle)
        pin.action()
        let pinned = commands()
        let unpin = try XCTUnwrap(pinned.first { $0.title == "Unpin" })
        XCTAssertNotEqual(pin.id, unpin.id, "Return must not run the opposite action after a pin change")
        XCTAssertEqual(library.pinnedSlugs, [vm.slug])
        XCTAssertEqual(pinned.filter { $0.title == "Go to Windows" }.map(\.subtitle),
                       ["Select this VM · windows", "Select this VM · other"])
        pin.action() // An old Pin command must not toggle the pin back or dismiss again.
        XCTAssertEqual(library.pinnedSlugs, [vm.slug])
        finder.action()
        XCTAssertEqual(revealed, [URL(fileURLWithPath: vm.bundlePath)])
        XCTAssertEqual(dismissals, 2)

        library.selectedID = other.slug
        unpin.action()
        finder.action()
        XCTAssertEqual(library.selectedID, other.slug)
        XCTAssertEqual(library.pinnedSlugs, [vm.slug])
        library.selectedID = vm.slug
        unpin.action()
        XCTAssertTrue(library.pinnedSlugs.isEmpty)
        XCTAssertEqual(commands().filter { $0.title == "Go to Windows" }.map(\.id), ["navigate.other", "navigate.windows"])
        library.vms.removeLast()
        pin.action()
        finder.action()
        library.selectedID = other.slug
        try XCTUnwrap(initial.first { $0.id == "navigate.windows" }).action()
        XCTAssertEqual(library.selectedID, other.slug)
        XCTAssertTrue(library.pinnedSlugs.isEmpty)
        XCTAssertEqual(revealed.count, 1)
        XCTAssertEqual(dismissals, 3)
        XCTAssertEqual(fixture.creations, [0, 0, 0])
    }

    /// A stopped ready VM offers Start, built from what already exists: listing creates no model or session.
    func testCurrentHVFReadyPendingAndStoppedSelectionsListWithoutCreatingOwners() throws {
        for pending in [false, true] {
            let fixture = Fixture()
            defer { fixture.clean() }
            let config = fixture.config(pending: pending)
            fixture.save(config)
            let library = fixture.library()
            library.selectedID = config.slug
            let start = pending ? [] : ["Start \(config.name)"]
            assertCommands(library, fixture: fixture, slug: config.slug, runtime: start)
            XCTAssertEqual(fixture.creations, [0, 0, 0])
            if !pending {
                let session = try XCTUnwrap(library.hvfRuntimeSession(for: config))
                let accepted = session.config
                assertCommands(library, fixture: fixture, slug: config.slug, runtime: start)
                XCTAssertEqual(session.connectionState, .stopped)
                XCTAssertEqual(session.config, accepted)
                XCTAssertTrue(library.hvfRuntimeSession(for: config) === session)
                XCTAssertEqual(fixture.runtimeCreations, 1)
            }
        }
    }

    /// A VM with runtime work offers Open Display; Shut Down only for this app's own run, as the Virtual Machine
    /// menu enables it.
    func testActiveSelectionOffersOpenDisplayAndShutDownForItsOwnRun() throws {
        let fixture = Fixture()
        defer { fixture.clean() }
        let config = fixture.config()
        fixture.save(config)
        let library = fixture.library()
        library.selectedID = config.slug
        let session = try XCTUnwrap(library.hvfRuntimeSession(for: config))
        session.connectionState = .booting
        assertCommands(library, fixture: fixture, slug: config.slug, runtime: ["Open Display for Windows"])

        let owned = try HvfOwnedRuntimeControllerTests.Fixture()
        defer { owned.clean() }
        session.process = owned.process
        session.ownedProcessIdentity = owned.controller.identity
        session.ownedController = owned.controller
        XCTAssertTrue(HvfVirtualMachineMenuState(session: session).stops)
        assertCommands(library, fixture: fixture, slug: config.slug, runtime: ["Open Display for Windows", "Shut Down Windows"])
        let shutDown = try XCTUnwrap(library.selectedPaletteCommands(dismiss: {}).first { $0.id.hasPrefix("stop.") })
        XCTAssertEqual(shutDown.subtitle, "Ask Windows to shut down")

        // A name alone no longer identifies which Windows will shut down.
        var other = config
        other.id = "other-windows"
        library.vms.insert(other, at: 0)
        XCTAssertEqual(library.selectedPaletteCommands(dismiss: {}).map(\.subtitle), [
            "Show this VM’s window · windows", "Ask Windows to shut down · windows",
        ])
        library.selectedID = other.slug
        XCTAssertEqual(library.selectedPaletteCommands(dismiss: {}).map(\.subtitle), [
            "Start this VM and open its window · other-windows",
        ])
        XCTAssertEqual(fixture.creations, [0, 1, 0], "listing creates no model; the session was created above")
    }

    func testStaleShutDownDoesNotStopAReplacementOrSwitchVMs() throws {
        let fixture = Fixture(); defer { fixture.clean() }
        let vm = fixture.config(); fixture.save(vm)
        let library = fixture.library(); library.selectedID = vm.slug
        let session = try XCTUnwrap(library.hvfRuntimeSession(for: vm))
        let first = try HvfOwnedRuntimeControllerTests.Fixture(), next = try HvfOwnedRuntimeControllerTests.Fixture()
        defer { first.clean(); next.clean() }
        var dismissals = 0
        func shutdown() throws -> PaletteCommand {
            try XCTUnwrap(library.selectedPaletteCommands { dismissals += 1 }.first { $0.title == "Shut Down Windows" })
        }
        first.bind(session)
        let previous = try shutdown()
        next.bind(session)
        let current = try shutdown()
        XCTAssertNotEqual(current.id, previous.id, "Return must not follow a replacement VM run")
        previous.action()
        XCTAssertNil(next.controller.operation)
        library.selectedID = "other"
        current.action()
        XCTAssertEqual(library.selectedID, "other")
        XCTAssertNil(next.controller.operation)
        XCTAssertEqual(dismissals, 0)
        library.selectedID = vm.slug
        let beforeReset = try XCTUnwrap(library.selectedPaletteCommands {
            session.guestBootChanged()
        }.first { $0.title == "Shut Down Windows" })
        beforeReset.action()
        XCTAssertNil(next.controller.operation, "The VM rebooted during dismissal")
        XCTAssertNotEqual(try shutdown().id, beforeReset.id)
        XCTAssertEqual(fixture.creations, [0, 1, 0])
    }

    func testOpenDisplayDoesNotTurnIntoStartWhenTheGuestStops() throws {
        let fixture = Fixture(); defer { fixture.clean() }
        let vm = fixture.config(); fixture.save(vm)
        let library = fixture.library(); library.selectedID = vm.slug
        let session = try XCTUnwrap(library.hvfRuntimeSession(for: vm))
        session.connectionState = .booting
        let open = try XCTUnwrap(library.selectedPaletteCommands(dismiss: {}).first)
        session.connectionState = .stopped
        let start = try XCTUnwrap(library.selectedPaletteCommands(dismiss: {}).first)
        XCTAssertNotEqual(open.id, start.id)
        open.action()
        XCTAssertEqual(fixture.creations, [0, 1, 0])
        XCTAssertEqual(session.connectionState, .stopped)
    }

    func testAllActiveRuntimeStatesKeepNavigationAfterMetadataChanges() throws {
        let states: [HvfConnectionState] = [.booting, .connected(host: "fixture"), .stopping, .timedOut]
        for state in states {
            let fixture = Fixture()
            defer { fixture.clean() }
            let original = fixture.config()
            fixture.save(original)
            let library = fixture.library()
            library.selectedID = original.slug
            let session = try XCTUnwrap(library.hvfRuntimeSession(for: original))
            session.connectionState = state
            session.config.ramMiB = 7680
            let accepted = session.config
            var changed = original
            changed.installPending = true
            fixture.save(changed)
            library.reload()
            assertCommands(library, fixture: fixture, slug: changed.slug)
            changed.backendKind = "fast-vz"
            changed.name = "Renamed Windows"
            fixture.save(changed)
            library.reload()
            assertCommands(library, fixture: fixture, slug: changed.slug)
            XCTAssertTrue(library.hvfRuntimeSession(for: changed) === session)
            XCTAssertEqual(session.connectionState, state)
            XCTAssertEqual(session.config, accepted)
            XCTAssertEqual(fixture.runtimeCreations, 1)
            XCTAssertEqual(fixture.installCreations, 0)
        }
    }

    func testValidatingAndQueuedInstallKeepNavigationAfterMetadataChanges() async throws {
        let fixture = Fixture()
        defer { fixture.clean() }
        let original = fixture.config(pending: true)
        fixture.save(original)
        let library = fixture.library()
        library.selectedID = original.slug
        let session = library.windowsInstallSession(for: original)
        let accepted = session.plan
        let acknowledgment = try XCTUnwrap(session.start())
        var changed = original
        changed.backendKind = "qemu-compat"
        changed.installPending = false
        fixture.save(changed)
        library.reload()
        XCTAssertEqual(session.stage, .validating)
        assertCommands(library, fixture: fixture, slug: changed.slug)
        XCTAssertTrue(library.windowsInstallSession(for: changed) === session)
        await acknowledgment.value

        XCTAssertEqual(session.stage, .preparingSource)
        XCTAssertEqual(fixture.queue.jobs.count, 1)
        changed.backendKind = "fast-vz"
        fixture.save(changed)
        library.reload()
        assertCommands(library, fixture: fixture, slug: changed.slug)
        XCTAssertTrue(library.windowsInstallSession(for: changed) === session)
        XCTAssertEqual(session.plan, accepted)
        XCTAssertEqual(fixture.installCreations, 1)
        XCTAssertEqual(fixture.runtimeCreations, 0)
    }

    func testExperimentalAndEmptySelectionsDoNotConstructGenericModels() {
        let fixture = Fixture()
        defer { fixture.clean() }
        fixture.save(fixture.config(kind: "fast-vz"))
        let library = fixture.library()
        let emptySelections: [String?] = [nil, "missing", LibraryModel.firstRunImportSelectionID]
        for selection in emptySelections {
            library.selectedID = selection
            XCTAssertTrue(library.selectedPaletteCommands(dismiss: {}).isEmpty)
        }
        XCTAssertEqual(fixture.creations, [0, 0, 0])
        library.selectedID = LibraryModel.hvfEngineSelectionID
        assertAdvancedNavigation(library, fixture: fixture)
        XCTAssertEqual(fixture.runtimeCreations, 0)
        let session = library.experimentalHvfRuntimeSession()
        let accepted = session.config
        assertAdvancedNavigation(library, fixture: fixture)
        XCTAssertTrue(library.experimentalHvfRuntimeSession() === session)
        XCTAssertEqual(session.config, accepted)
        XCTAssertEqual(session.connectionState, .stopped)
        XCTAssertEqual(fixture.runtimeCreations, 1)
    }

    func testRetiredEngineSelectionsOfferNoRuntimeCommands() throws {
        for kind in ["fast-vz", "qemu-compat"] {
            let fixture = Fixture()
            defer { fixture.clean() }
            let config = fixture.config(kind: kind)
            fixture.save(config)
            let library = fixture.library()
            library.selectedID = config.slug
            assertCommands(library, fixture: fixture, slug: config.slug)
            XCTAssertEqual(fixture.creations, [0, 0, 0])
        }
    }
}
