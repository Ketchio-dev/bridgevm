import SwiftUI
import XCTest
@testable import BridgeVMControl

/// Through the real view values (no window): the actions menu's accessibility identifier
/// is attached to the Menu itself, and the live workspace row shows that menu, not a bare one.
@MainActor
final class LibraryVMActionsMenuValueTests: XCTestCase {
    func testTheIdentifierIsAttachedToTheMenuItselfAndTheWorkspaceRowShowsIt() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("bridgevm-actions-menu-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let library = LibraryModel(rootURL: root, migrateLegacy: false, startsModelsAutomatically: false)
        let config = VMConfig(id: "amber", name: "Amber", displayName: "Amber",
            backendKind: "hvf-engine", bootMode: "windows-hvf", bundlePath: root.appendingPathComponent("amber/bundle").path,
            runnerPath: "", launchSpecPath: "", handoffPath: "", sshKeyPath: "", sshUser: "", leasesPath: "",
            guestName: "owned", displayWidth: 1280, displayHeight: 800)
        let menu = LibraryVMActionsMenu(library: library, config: config, size: CGSize(width: 30, height: 30))
        XCTAssertEqual(LibraryVMActionsMenu.identifier, "bridgevm.library.vm-actions")
        let identified = attached("\"bridgevm.library.vm-actions\"", in: menu.body)
        XCTAssertEqual(identified.count, 1, "one accessibility attachment carries the identifier")
        XCTAssertEqual(identified.map { menus(in: $0) }, [1], "and it wraps the Menu itself")
        XCTAssertEqual(menus(in: menu.body), 1)
        let row = LibraryWorkspaceRow(library: library, config: config,
            model: library.model(for: config), selected: false).body
        XCTAssertEqual(values(LibraryVMActionsMenu.self, in: row).count, 1, "the live row shows the shared menu")
        XCTAssertEqual(menus(in: row), 0, "and no bare Menu")
    }

    /// The dashboard's More Actions menu listed only Refresh Library and Duplicate, so the VM on screen
    /// could not be moved or deleted from there, and the row's menu had no Settings or Show in Finder.
    func testTheRowAndBothDashboardBarsListTheSameVMActions() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("bridgevm-actions-menu-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let library = LibraryModel(rootURL: root, migrateLegacy: false, startsModelsAutomatically: false)
        let config = VMConfig(id: "amber", name: "Amber", displayName: "Amber",
            backendKind: "hvf-engine", bootMode: "windows-hvf", bundlePath: root.appendingPathComponent("amber/bundle").path,
            runnerPath: "", launchSpecPath: "", handoffPath: "", sshKeyPath: "", sshUser: "", leasesPath: "",
            guestName: "owned", displayWidth: 1280, displayHeight: 800)
        let model = library.model(for: config)
        let engine = HvfEngineConfig(targetDiskPath: "disk", uefiVarsPath: "vars", evidenceDir: "unused",
            watchdogMs: nil, ramMiB: 6144, smpCpus: 4, clipboardSync: false, shareHostDir: nil,
            shareGuestDir: nil, virtioNet: false, virtioGpu3d: false, nvmeBufferedIO: false,
            ctlFilePath: "unused/agent.ctl")
        let session = HvfEngineSession(config: engine, repoRoot: root) { _ in false }
        let expected = ["Settings…", "Show in Finder", "Pin to Top", "—", "Start when BridgeVM opens", "Duplicate…",
                        "Move to Another Folder…", "—", "Refresh Library", "—", "Delete…"]
        let row = LibraryWorkspaceRow(library: library, config: config, model: model, selected: false).body
        XCTAssertEqual(menuItems(in: row), [expected], "the row's actions menu")
        let bars: [(String, Any)] = [
            ("running controls", LibraryDashboardRuntimeControls(config: config, model: model, library: library,
                session: session, showAdvanced: {}).actionBar(restartEnabled: true, restart: {},
                    pauseEnabled: true, paused: false, pause: {})),
            ("unavailable controls", LibraryDashboardUnavailableRuntimeControls(config: config, model: model,
                library: library, showAdvanced: {}).body),
        ]
        for (name, body) in bars {
            let bar = try XCTUnwrap(values(LibraryDashboardActionBar.self, in: body).first, name)
            // The bar has one layout per width (one row, two rows, icon-only Settings); each shows the menu.
            let menus = menuItems(in: bar.body)
            XCTAssertFalse(menus.isEmpty, name)
            XCTAssertEqual(menus, Array(repeating: expected, count: menus.count), "the dashboard's More Actions menu (\(name))")
        }
    }

    func testKeyboardMenuPinsTheSelectedVMWithoutCreatingASession() throws {
        let suite = "library-pin-menu-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let f = try HvfRuntimeSessionStoreFixture(); defer { f.clean() }
        let config = f.config(); f.save(config)
        let library = f.library()
        let bar = try XCTUnwrap(LibraryVirtualMachineMenuItems(library: library,
            presentation: .constant(LibraryWindowPresentation())))
        library.pinDefaults = defaults
        let menu = try XCTUnwrap(values(LibraryVMContextMenu.self, in: bar.body).first)
        menu.togglePin()
        XCTAssertEqual(library.pinnedSlugs, [config.slug])
        XCTAssertTrue(f.runtimeConfigs.isEmpty)
        XCTAssertTrue(library.cachedControlModels.isEmpty)
        // Reading the whole menu also evaluates the startup toggle, which can create a session.
        XCTAssertTrue(titles(in: menu).contains("Unpin"))
        menu.togglePin()
        XCTAssertTrue(library.pinnedSlugs.isEmpty)
        XCTAssertTrue(titles(in: menu).contains("Pin to Top"))
    }

    /// The titles of every Menu in `value` ("—" for a divider), looking inside the shared actions views.
    private func menuItems(in value: Any, depth: Int = 0) -> [[String]] {
        if let menu = value as? LibraryVMActionsMenu { return menuItems(in: menu.body, depth: depth + 1) }
        let mirror = Mirror(reflecting: value)
        if String(describing: Swift.type(of: value)).hasPrefix("Menu<") {
            return [mirror.children.filter { $0.label == "content" }.flatMap { titles(in: $0.value) }]
        }
        guard depth < 64, mirror.displayStyle != .class else { return [] }
        return mirror.children.flatMap { menuItems(in: $0.value, depth: depth + 1) }
    }
    private func titles(in value: Any, depth: Int = 0) -> [String] {
        if let items = value as? LibraryVMContextMenu { return titles(in: items.body, depth: depth + 1) }
        if value is Divider { return ["—"] }
        if let key = value as? LocalizedStringKey {
            return Mirror(reflecting: key).children.compactMap { $0.label == "key" ? $0.value as? String : nil }
        }
        let mirror = Mirror(reflecting: value)
        // A Text keeps its key in a class. Modifiers and help tags are not item titles.
        guard depth < 64, mirror.displayStyle != .class || String(describing: Swift.type(of: value)).contains("TextStorage")
        else { return [] }
        return mirror.children.filter { $0.label != "modifier" && $0.label != "text" }
            .flatMap { titles(in: $0.value, depth: depth + 1) }
    }

    /// The content of every modifier whose dump contains `text`.
    private func attached(_ text: String, in value: Any, depth: Int = 0) -> [Any] {
        let mirror = Mirror(reflecting: value)
        if String(describing: Swift.type(of: value)).hasPrefix("ModifiedContent<"),
           let modifier = mirror.children.first(where: { $0.label == "modifier" })?.value,
           let content = mirror.children.first(where: { $0.label == "content" })?.value {
            var dumped = ""; dump(modifier, to: &dumped)
            if dumped.contains(text) { return [content] + attached(text, in: content, depth: depth + 1) }
        }
        guard depth < 64, mirror.displayStyle != .class else { return [] }
        return mirror.children.flatMap { attached(text, in: $0.value, depth: depth + 1) }
    }
    private func menus(in value: Any, depth: Int = 0) -> Int {
        if String(describing: Swift.type(of: value)).hasPrefix("Menu<") { return 1 }
        let mirror = Mirror(reflecting: value)
        guard depth < 64, mirror.displayStyle != .class else { return 0 }
        return mirror.children.reduce(0) { $0 + menus(in: $1.value, depth: depth + 1) }
    }
    private func values<T>(_ type: T.Type, in value: Any) -> [T] {
        if let typed = value as? T { return [typed] }
        let mirror = Mirror(reflecting: value)
        guard mirror.displayStyle != .class else { return [] }
        return mirror.children.flatMap { values(type, in: $0.value) }
    }
}
