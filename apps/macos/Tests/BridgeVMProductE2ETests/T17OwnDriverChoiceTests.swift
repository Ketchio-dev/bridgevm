import XCTest
@testable import BridgeVMProductE2E

final class T17OwnDriverChoiceTests: XCTestCase {
    func testCollapsedDriverRowsAreOpenedBeforeTheFolderIsChosen() throws {
        let ui = DriverUI(folderVisible: false)
        try T17OwnDriverChoice.choose(folder: "/drivers", manifest: "/drivers.tsv", ui: ui)
        XCTAssertEqual(ui.events, [
            "wait bridgevm.create.windows.guest-payload.choose 1.0", "expand bridgevm.create.windows.own-drivers 10.0",
            "choose /drivers bridgevm.create.windows.guest-payload.choose 15.0",
            "choose /drivers.tsv bridgevm.create.windows.guest-manifest.choose 15.0",
        ])
    }

    func testOpenDriverRowsAreNotToggledClosed() throws {
        let ui = DriverUI(folderVisible: true)
        try T17OwnDriverChoice.choose(folder: "/drivers", manifest: "/drivers.tsv", ui: ui)
        XCTAssertFalse(ui.events.contains { $0.hasPrefix("expand ") })
        XCTAssertEqual(ui.events.last, "choose /drivers.tsv bridgevm.create.windows.guest-manifest.choose 15.0")
    }
}

private final class DriverUI: T17UIControlling {
    var events: [String] = []; let folderVisible: Bool
    init(folderVisible: Bool) { self.folderVisible = folderVisible }
    func waitFor(_ identifier: String, timeout: TimeInterval) throws {
        events.append("wait \(identifier) \(timeout)")
        if !folderVisible { throw T17Blocker(code: "ui-element-missing", detail: "absent") }
    }
    func expand(_ identifier: String, timeout: TimeInterval) throws { events.append("expand \(identifier) \(timeout)") }
    func choose(path: String, from identifier: String, timeout: TimeInterval) throws {
        events.append("choose \(path) \(identifier) \(timeout)")
    }
    func press(_ identifier: String, timeout: TimeInterval) throws {}
    func setText(_ value: String, identifier: String, timeout: TimeInterval) throws {}
    func fill(_ value: String, identifier: String, timeout: TimeInterval) throws {}
    func setToggle(_ enabled: Bool, identifier: String, timeout: TimeInterval) throws {}
    func text(_ identifier: String, timeout: TimeInterval) throws -> String { "" }
    func optionalTexts(_ identifiers: Set<String>) throws -> [String: String] { [:] }
    func clickDisplaySurface(at spot: CGPoint, timeout: TimeInterval) throws {}
    func displayPresses() -> String? { nil }
}
