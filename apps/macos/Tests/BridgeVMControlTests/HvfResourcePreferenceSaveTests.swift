import SwiftUI
import XCTest
@testable import BridgeVMControl

/// A library VM's RAM and CPU on the runtime page are saved in vm.json (`memMiB`, `cpuCount`) like the
/// other runtime-view preferences, so the dashboard's start uses them; before, the steppers were
/// view-local and a dashboard start silently used vm.json's old values.
@MainActor
final class HvfResourcePreferenceSaveTests: XCTestCase {
    private func dashboardLaunch(_ library: LibraryModel, _ saved: VMConfig) throws -> HvfEngineConfig {
        try XCTUnwrap(HvfEngineConfig.libraryVM(library.latestConfiguration(for: saved), rootURL: library.rootURL,
            e2eHostDiagnosticStopAdmitted: library.e2eHostDiagnosticStopAdmitted))
    }

    private func lines(_ data: Data) -> [Substring] {
        String(decoding: data, as: UTF8.self).split(separator: "\n")
            .filter { !$0.contains("\"memMiB\" :") && !$0.contains("\"cpuCount\" :") }
    }

    /// A save of only memMiB/cpuCount keeps the stopped runtime page and its session (the clipboard,
    /// network and other preferences already do): the session is rebound in place with the saved
    /// values, and nothing tells the user the registration changed under the page.
    func testSavingOnlyResourcesRebindsTheSessionInPlace() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        XCTAssertNil(session.saveLibraryPreference("메모리·CPU 설정", publish: { VMRegistrationWriter.commit($0, to: $1) }) {
            $0.memMiB = 8192; $0.cpuCount = 6
        })
        XCTAssertTrue(library.hvfRuntimeDetailSession(for: saved) === session, "the page keeps its session")
        XCTAssertNil(library.operationError)
        XCTAssertEqual(session.config.ramMiB, 8192, "the header shows the saved value")
        XCTAssertEqual(session.config.smpCpus, 6)
        XCTAssertEqual(session.config.libraryContext?.config.memMiB, 8192)
    }

    func testUseDefaultsSavesOnlyMemoryAndCPUsForTheNextStart() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        var saved = fixture.config()
        saved.memMiB = 2048
        saved.cpuCount = 2
        saved.networkEnabled = false
        fixture.save(saved)
        let original = try Data(contentsOf: fixture.registration(saved))
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        var ram = saved.hvfRAMMiB, cpus = saved.hvfCPUs
        let setting = HvfResourceSetting(session: session,
            ramMiB: Binding(get: { ram }, set: { ram = $0 }), cpus: Binding(get: { cpus }, set: { cpus = $0 }))
        let state = HvfSuspend.stateURL(bundlePath: saved.bundlePath)
        try FileManager.default.createDirectory(at: state.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("state".utf8).write(to: state)
        XCTAssertFalse(setting.canUseDefaults)
        setting.useDefaults()
        XCTAssertEqual(try Data(contentsOf: fixture.registration(saved)), original)
        try FileManager.default.removeItem(at: state)
        XCTAssertTrue(setting.canUseDefaults)
        setting.useDefaults()
        XCTAssertFalse(setting.canUseDefaults)
        XCTAssertEqual(ram, CreateVMMemoryOptions.current.recommendedMiB)
        XCTAssertEqual(cpus, 4)
        let launch = try dashboardLaunch(library, saved)
        XCTAssertEqual(launch.ramMiB, CreateVMMemoryOptions.current.recommendedMiB)
        XCTAssertEqual(launch.smpCpus, 4)
        XCTAssertEqual(lines(try Data(contentsOf: fixture.registration(saved))), lines(original))
    }

    func testMatchingALiveSnapshotChangesOnlyCPUAndMemoryWhileShutDown() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        var saved = fixture.config()
        saved.memMiB = 2048
        saved.cpuCount = 2
        saved.networkEnabled = false
        fixture.save(saved)
        let original = try Data(contentsOf: fixture.registration(saved))
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let resources = try XCTUnwrap(HvfSavedHardware(shape: "cpus=4 ram=4294967296"))
        let state = HvfSuspend.stateURL(bundlePath: saved.bundlePath)
        try FileManager.default.createDirectory(at: state.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("state".utf8).write(to: state)
        session.snapshotModel.useResources(resources, session: session)
        XCTAssertTrue(session.snapshotModel.failed)
        XCTAssertEqual(try Data(contentsOf: fixture.registration(saved)), original)
        try FileManager.default.removeItem(at: state)
        session.snapshotModel.useResources(resources, session: session)
        XCTAssertFalse(session.snapshotModel.failed)
        XCTAssertFalse(resources.differs(from: session.config))
        XCTAssertFalse(resources.differs(from: try dashboardLaunch(library, saved)))
        XCTAssertEqual(lines(try Data(contentsOf: fixture.registration(saved))), lines(original))
    }

    func testAStepperChangeIsSavedAndTheDashboardStartUsesIt() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let url = fixture.registration(saved), original = try Data(contentsOf: url)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        XCTAssertEqual(try dashboardLaunch(library, saved).ramMiB, 6144)

        // 4 GiB: inside the Settings range on any Mac (it follows the Mac's memory and keeps the saved 6 GiB).
        XCTAssertTrue(session.applyResources(memMiB: 4096, cpus: 4) == (4096, 4, nil))
        let memory = try Data(contentsOf: url)
        XCTAssertTrue(String(decoding: memory, as: UTF8.self).contains("\"memMiB\" : 4096"))
        XCTAssertFalse(String(decoding: memory, as: UTF8.self).contains("cpuCount"), "an unchanged CPU count is not written")
        XCTAssertTrue(session.applyResources(memMiB: 4096, cpus: 6) == (4096, 6, nil))
        XCTAssertEqual(lines(try Data(contentsOf: url)), lines(original), "every other vm.json line is unchanged")

        let launch = try dashboardLaunch(library, saved)
        XCTAssertEqual(launch.ramMiB, 4096, "the dashboard's start uses the page's value")
        XCTAssertEqual(launch.smpCpus, 6)
        XCTAssertTrue(library.hvfRuntimeDetailSession(for: saved) === session)
        XCTAssertEqual(session.config.ramMiB, 4096)
        XCTAssertEqual(session.config.smpCpus, 6)
        XCTAssertNil(library.operationError)
    }

    func testRefusedWhileRunningOrBusyAndTheSteppersShowTheSavedValues() throws {
        for state in [HvfConnectionState.booting, .connected(host: "fixture"), .stopping, .timedOut] {
            let fixture = try HvfRuntimeSessionStoreFixture()
            defer { fixture.clean() }
            var saved = fixture.config(); saved.memMiB = 4096; fixture.save(saved)
            let url = fixture.registration(saved), original = try Data(contentsOf: url)
            let library = fixture.library()
            let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
            let setting = HvfResourceSetting(session: session, ramMiB: .constant(4096), cpus: .constant(4))
            XCTAssertFalse(setting.isDisabled)
            session.connectionState = state
            XCTAssertTrue(setting.isDisabled, "\(state)")
            XCTAssertTrue(session.applyResources(memMiB: 2048, cpus: 6)
                == (4096, 4, "Shut down Windows before changing this setting."), "\(state)")
            XCTAssertEqual(try Data(contentsOf: url), original)
            XCTAssertEqual(try dashboardLaunch(library, saved).ramMiB, 4096)
            session.connectionState = .stopped
        }
    }

    /// Settings offered 1–32 GiB on any Mac; it now offers what Create offers there (host RAM less 4 GiB,
    /// from 2 GiB), and a VM saved with more, or less, keeps its value selectable.
    func testMemoryRangeIsWhatCreateOffersAndKeepsTheSavedValue() {
        let eightGiB = CreateVMMemoryOptions(hostBytes: 8 << 30), sixtyFourGiB = CreateVMMemoryOptions(hostBytes: 64 << 30)
        XCTAssertEqual(eightGiB.settingsRangeMiB(keeping: 4096), 2048...4096)
        XCTAssertEqual(sixtyFourGiB.settingsRangeMiB(keeping: 6144), 2048...32768)
        XCTAssertEqual(eightGiB.settingsRangeMiB(keeping: 16384), 2048...16384, "a saved value above the ceiling stays")
        XCTAssertEqual(eightGiB.settingsRangeMiB(keeping: 1024), 1024...4096, "so does one below the minimum")
    }

    /// A VM made on a Mac with more cores keeps its CPU count on a smaller Mac, above this Mac's Settings
    /// limit. It can be lowered one step at a time, as memory saved above this Mac's ceiling can; before,
    /// every value between this Mac's limit and the saved one was refused and the stepper snapped back.
    func testACPUCountSavedAboveThisMacsLimitCanBeLowered() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        var saved = fixture.config(); saved.cpuCount = VMResourceLimits.maximumCPU + 2; fixture.save(saved)
        let url = fixture.registration(saved)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let lower = VMResourceLimits.maximumCPU + 1
        let result = session.applyResources(memMiB: 6144, cpus: lower)
        XCTAssertTrue(result == (6144, lower, nil), "\(result)")
        XCTAssertTrue(String(decoding: try Data(contentsOf: url), as: UTF8.self).contains("\"cpuCount\" : \(lower)"))
        XCTAssertEqual(session.config.smpCpus, lower)
    }

    /// Memory outside that range and CPUs outside VMResourceLimits are refused.
    func testAValueOutsideTheLimitsIsRefused() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let url = fixture.registration(saved), original = try Data(contentsOf: url)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let limits = HvfEngineSession.resourceLimitsMessage(
            memoryMiB: CreateVMMemoryOptions.current.settingsRangeMiB(keeping: 6144))
        XCTAssertTrue(session.applyResources(memMiB: 64 * 1024, cpus: 4) == (6144, 4, limits))
        XCTAssertTrue(session.applyResources(memMiB: 6144, cpus: VMResourceLimits.maximumCPU + 1) == (6144, 4, limits))
        XCTAssertTrue(session.applyResources(memMiB: 1024, cpus: 4) == (6144, 4, limits))
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertTrue(probe.lookups.isEmpty, "refused before the save checks")
    }

    func testExperimentalEntryKeepsViewLocalValues() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        let library = fixture.library()
        let session = library.experimentalHvfRuntimeSession()
        session.connectionState = .booting
        XCTAssertFalse(HvfResourceSetting(session: session, ramMiB: .constant(6144), cpus: .constant(4)).isDisabled)
        XCTAssertTrue(session.applyResources(memMiB: 48 * 1024, cpus: 16) == (48 * 1024, 16, nil))
        XCTAssertEqual(session.config.ramMiB, 6144, "the experimental default is unchanged by a view-local edit")
        XCTAssertTrue(library.vms.isEmpty)
        session.connectionState = .stopped
    }
}
