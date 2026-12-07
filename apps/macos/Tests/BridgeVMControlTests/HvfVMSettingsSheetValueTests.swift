import SwiftUI
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfVMSettingsSheetValueTests: XCTestCase {
    private func values<T>(_ type: T.Type, in value: Any) -> [T] {
        if let typed = value as? T { return [typed] }
        let mirror = Mirror(reflecting: value)
        guard mirror.displayStyle != .class else { return [] }
        return mirror.children.flatMap { values(type, in: $0.value) }
    }

    /// The form as text in order; this module's views placed directly in it are shown by their bodies.
    private func formText(_ value: Any) -> String {
        let name = String(reflecting: type(of: value)), mirror = Mirror(reflecting: value)
        var text = ""
        if name.hasPrefix("SwiftUI.Section<") {
            dump(value, to: &text)
        } else if name.hasPrefix("BridgeVMControl."), let view = value as? any View {
            dump(body(of: view), to: &text)
        } else if mirror.displayStyle != .class {
            text = mirror.children.map { formText($0.value) }.joined()
        }
        return text
    }

    private func body<V: View>(of view: V) -> Any { view.body }

    private func assertMoved<T>(_ type: T.Type, sheet: Any, advanced: Any,
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(values(type, in: sheet).count, 1, "one \(type) in settings", file: file, line: line)
        XCTAssertEqual(values(type, in: advanced).count, 0, "no \(type) in advanced", file: file, line: line)
    }

    /// Disks stay GiB (Finder counts files in decimal GB); memory reads GB, as macOS shows it.
    func testDiskSizesUseGiBMemoryUsesGBAndDriverExplainsUnavailableState() throws {
        XCTAssertEqual(HvfDiskSizeSetting.sizeText(64 << 30), "64 GiB")
        XCTAssertEqual(HvfDiskSizeSetting.sizeText(3 << 29), "1.5 GiB")
        XCTAssertEqual(VMResourceLimits.memoryText(mib: 6144), "6 GB")
        XCTAssertEqual(VMResourceLimits.memoryText(mib: 1536), "1.5 GB")
        XCTAssertEqual(VMResourceLimits.memoryText(mib: 1280), "1.25 GB")
        XCTAssertEqual(VMResourceLimits.cpuText(1), "1 CPU")
        XCTAssertEqual(VMResourceLimits.cpuText(4), "4 CPUs")
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let library = fixture.library()
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        XCTAssertEqual(HvfDisplayDriverInstall.unavailableReason(session), "Start Windows and wait for it to connect.")
        session.connectionState = .connected(host: "fixture")
        XCTAssertEqual(HvfDisplayDriverInstall.unavailableReason(session), "Wait for Guest Tools to start in Windows.")
        session.serviceStarted = true
        XCTAssertNil(HvfDisplayDriverInstall.unavailableReason(session))
        session.connectionState = .stopped
    }

    func testEachSettingOccursOnceInSheetAndNotInAdvanced() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        var saved = fixture.config()
        saved.virtioDisplayDriverInstalled = true
        saved.networkEnabled = true
        fixture.save(saved)
        let library = fixture.library()
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let sheet = HvfVMSettingsSheet(session: session).settingsForm
        let advanced = HvfEngineView(session: session).body
        assertMoved(HvfStartCloseSettings.self, sheet: sheet, advanced: advanced)
        assertMoved(HvfResourceSetting.self, sheet: sheet, advanced: advanced)
        assertMoved(HvfDiskSizeSetting.self, sheet: sheet, advanced: advanced)
        assertMoved(HvfRetinaResolutionToggle.self, sheet: sheet, advanced: advanced)
        assertMoved(HvfGuestResolutionPicker.self, sheet: sheet, advanced: advanced)
        assertMoved(HvfDisplayDriverInstallButton.self, sheet: sheet, advanced: advanced)
        assertMoved(HvfHardwareCursorToggle.self, sheet: sheet, advanced: advanced)
        assertMoved(HvfSharedFolderSettings.self, sheet: sheet, advanced: advanced)
        assertMoved(HvfClipboardSyncToggle.self, sheet: sheet, advanced: advanced)
        assertMoved(HvfGuestPrintToggle.self, sheet: sheet, advanced: advanced)
        assertMoved(HvfGuestLinksToggle.self, sheet: sheet, advanced: advanced)
        assertMoved(HvfNetworkToggle.self, sheet: sheet, advanced: advanced)
        assertMoved(HvfPortForwardSetting.self, sheet: sheet, advanced: advanced)
        assertMoved(HvfCommandKeyPicker.self, sheet: sheet, advanced: advanced)
        assertMoved(HvfMicrophoneToggle.self, sheet: sheet, advanced: advanced)
        assertMoved(HvfDurableDiskWritesToggle.self, sheet: sheet, advanced: advanced)
        assertMoved(HvfWindowsSnapshotCard.self, sheet: sheet, advanced: advanced)
    }

    /// This VM's rows come first; the two app-wide preferences follow under one "All VMs" header
    /// instead of sitting between them, each with a caption that says "Applies to all VMs."
    func testAppWidePreferencesFollowThisVMsRowsUnderOneAllVMsHeader() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let library = fixture.library()
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let text = formText(HvfVMSettingsSheet(session: session).settingsForm)
        XCTAssertFalse(text.contains("Applies to all VMs"), "the section header says it once")
        XCTAssertTrue(text.contains("\"The display can still turn off, and closing the lid still puts the Mac to sleep.\""))
        let rows = ["VM name", "Start this VM when BridgeVM opens", "All VMs",
                    "Keep Mac awake while Windows is running or installing", "When the VM window closes"]
        let found = rows.map { text.range(of: "\"\($0)\"")?.lowerBound }
        XCTAssertEqual(found.map { $0 != nil }, rows.map { _ in true }, "\(rows)")
        let order = found.compactMap { $0 }
        XCTAssertEqual(order, order.sorted(), "this VM's rows, then the All VMs header, then the app-wide rows")
    }

    func testAutoStartUsesExistingRegistrationSavePath() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let library = fixture.library()
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        XCTAssertNil(session.saveLibraryPreference("자동 시작 설정", publish: { VMRegistrationWriter.commit($0, to: $1) }) {
            $0.startWithBridgeVM = true
        })
        let file = try JSONDecoder().decode(VMConfig.self, from: Data(contentsOf: fixture.registration(saved)))
        XCTAssertEqual(file.startWithBridgeVM, true)
        XCTAssertEqual(session.config.libraryContext?.config.startWithBridgeVM, true)
        XCTAssertEqual(fixture.processLookups, 1, "Saving uses the existing disk-in-use safety check")
        fixture.processLookups = 0
    }
    func testNetworkToggleInSheetUsesExistingSavePath() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        var saved = fixture.config(); saved.networkEnabled = true; fixture.save(saved)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let sheet = HvfVMSettingsSheet(session: session).settingsForm
        let control = try XCTUnwrap(values(HvfNetworkToggle.self, in: sheet).first)
        // The exact action used by Toggle, not a reflection of SwiftUI's opaque Binding storage.
        control.update(false)
        let file = try JSONDecoder().decode(VMConfig.self, from: Data(contentsOf: fixture.registration(saved)))
        XCTAssertEqual(file.networkEnabled, false)
        XCTAssertFalse(session.config.virtioNet)
        XCTAssertEqual(library.latestConfiguration(for: saved).networkEnabled, false)
        XCTAssertEqual(probe.lookups, [session.config.targetDiskPath])
    }

    func testExternalChangeSurvivesAnotherControlSaveFromAlreadyOpenedSheet() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        var saved = fixture.config(); saved.networkEnabled = true; fixture.save(saved)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let sheet = HvfVMSettingsSheet(session: session)
        XCTAssertNil(session.saveLibraryPreference("외부 디스플레이 설정", publish: {
            VMRegistrationWriter.commit($0, to: $1)
        }) { $0.virtioDisplayDriverInstalled = true })
        let network = try XCTUnwrap(values(HvfNetworkToggle.self, in: sheet.settingsForm).first)
        network.update(false)
        let file = try JSONDecoder().decode(VMConfig.self, from: Data(contentsOf: fixture.registration(saved)))
        XCTAssertEqual(file.virtioDisplayDriverInstalled, true)
        XCTAssertEqual(file.networkEnabled, false)
        XCTAssertEqual(session.config.libraryContext?.config.virtioDisplayDriverInstalled, true)
    }

    func testRunningSheetShowsNoticeAndKeepsExistingControlDisabling() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        var saved = fixture.config(); saved.virtioDisplayDriverInstalled = true; fixture.save(saved)
        let library = fixture.library()
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let sheet = HvfVMSettingsSheet(session: session)
        XCTAssertNil(sheet.runningNoticeText)
        // While a snapshot runs Windows is already off: the notice says what to wait for.
        let snapshot = try XCTUnwrap(session.reserveRuntimeMutation(kind: .snapshot))
        XCTAssertEqual(sheet.runningNoticeText, "A snapshot of this VM is being created, restored or deleted. Try again when it finishes.")
        session.finishRuntimeMutation(snapshot)
        session.connectionState = .booting
        defer { session.connectionState = .stopped }
        let running = sheet.settingsForm
        XCTAssertEqual(sheet.runningNoticeText, "Shut down Windows to change settings that are currently unavailable.")
        XCTAssertTrue(try XCTUnwrap(values(HvfResourceSetting.self, in: running).first).isDisabled)
        XCTAssertTrue(try XCTUnwrap(values(HvfNetworkToggle.self, in: running).first).isDisabled)
        XCTAssertFalse(try XCTUnwrap(values(HvfClipboardSyncToggle.self, in: running).first).isDisabled,
                       "it switches the running VM (BVCLIPSYNC) and is saved when the VM stops")
        XCTAssertTrue(try XCTUnwrap(values(HvfSharedFolderSettings.self, in: running).first).isDisabled)
        XCTAssertTrue(try XCTUnwrap(values(HvfGuestResolutionPicker.self, in: running).first).isDisabled)
        XCTAssertFalse(try XCTUnwrap(values(HvfRetinaResolutionToggle.self, in: running).first).isDisabled,
                       "host-only: it applies at once and is saved when the VM stops")
        XCTAssertFalse(try XCTUnwrap(values(HvfCommandKeyPicker.self, in: running).first).isDisabled,
                       "host-only: it applies at once and is saved when the VM stops")
        XCTAssertTrue(try XCTUnwrap(values(HvfMicrophoneToggle.self, in: running).first).isDisabled)
        XCTAssertTrue(try XCTUnwrap(values(HvfDurableDiskWritesToggle.self, in: running).first).isDisabled)
        XCTAssertFalse(session.libraryPreferencesEditable, "print, links and cursor keep their own stopped-only guard")
        XCTAssertTrue(session.hasActiveRuntimeWork, "snapshot keeps its running-work guard")
        // Driver installation intentionally remains a running-guest operation.
    }
}
