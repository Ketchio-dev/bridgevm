import AppKit
import SwiftUI
import XCTest
@testable import BridgeVMControl

@MainActor
final class CloneWindowsHVFSheetTests: XCTestCase {
    func testSuspendedDuplicateWarnsBeforeDiscardingWork() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        var vm = fixture.config()
        vm.rollbackEnabled = true
        fixture.save(vm)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        try Data([1]).write(to: HvfSuspend.stateURL(bundlePath: vm.bundlePath))
        XCTAssertNil(library.requestWindowsClone(vm))
        XCTAssertTrue(library.cloneError?.contains("copy important files outside the VM") == true)
        XCTAssertTrue(HvfSuspend.isSuspended(bundlePath: vm.bundlePath))
    }

    func testOnlyMatchingNamesShowTheOriginalVMID() throws {
        let fixture = try VMCloneDestinationFixture()
        let library = LibraryModel(rootURL: fixture.library, migrateLegacy: false, startsModelsAutomatically: false)
        var source = fixture.config(windows: true)
        source.name = "업무"
        var other = source
        other.id = "copy"
        other.name = source.name.decomposedStringWithCanonicalMapping
        library.vms = [source]
        XCTAssertNil(CloneWindowsHVFSheet(library: library, config: source).sourceID)
        library.vms.append(other)
        for vm in library.vms {
            let sheet = CloneWindowsHVFSheet(library: library, config: vm)
            XCTAssertEqual(sheet.sourceID, vm.slug)
        }
    }

    func testDuplicateAvoidsExistingDisplayNamesAndIDsKeptAfterRenaming() async throws {
        let fixture = try VMCloneDestinationFixture()
        let library = LibraryModel(rootURL: fixture.library, migrateLegacy: false, startsModelsAutomatically: false)
        var source = fixture.config(windows: true)
        source.name = "업무"
        var first = source
        first.id = "renamed"
        first.name = "업무 Copy".decomposedStringWithCanonicalMapping
        var second = source
        second.id = VMLibrary.registrationSlug(for: "업무 Copy 2")
        second.name = "Archive"
        library.vms = [source, first, second]
        let name = try await suggestedName(for: source, in: library)
        XCTAssertEqual(name, "업무 Copy 3")
    }

    private func suggestedName(for source: VMConfig, in library: LibraryModel) async throws -> String {
        let host = NSHostingView(rootView: CloneWindowsHVFSheet(library: library, config: source))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 480, height: 320),
                              styleMask: [], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        await FirstRunOptionalRecoveryFixture.settle(host)
        return try XCTUnwrap(FirstRunOptionalRecoveryFixture.fields(host).first?.stringValue)
    }

    func testSuggestedNameCanBeUsedWhenTheSourceNameAlreadyFillsTheLimit() async throws {
        let fixture = try VMCloneDestinationFixture()
        let library = LibraryModel(rootURL: fixture.library, migrateLegacy: false, startsModelsAutomatically: false)
        for sourceName in [String(repeating: "A", count: VMLibrary.maximumVMNameCharacters),
                           String(repeating: "한", count: VMLibrary.maximumVMSlugBytes / 3)] {
            var source = fixture.config(windows: true)
            source.name = sourceName
            XCTAssertEqual(VMLibrary.normalizedVMName(source.name), sourceName)
            let name = try await suggestedName(for: source, in: library)
            XCTAssertTrue(name.hasSuffix(" Copy"))
            XCTAssertTrue(name.hasPrefix(String(sourceName.prefix(10))))
            XCTAssertEqual(VMLibrary.normalizedVMName(name), name)
        }
    }
}
