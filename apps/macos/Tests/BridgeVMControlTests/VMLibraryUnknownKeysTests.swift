import XCTest
@testable import BridgeVMControl

/// vm.json keys this build doesn't know (a newer BridgeVM's settings) survive its saves.
final class VMLibraryUnknownKeysTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("vmjson-unknown-keys-" + UUID().uuidString, isDirectory: true)
    private var url: URL { root.appendingPathComponent("windows/vm.json") }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func config() -> VMConfig {
        VMConfig(id: "windows", name: "windows", displayName: "Windows 11 – Ü", backendKind: "hvf-engine",
            bootMode: "windows-hvf", bundlePath: root.appendingPathComponent("windows/bundle").path,
            runnerPath: "", launchSpecPath: "", handoffPath: "", sshKeyPath: "", sshUser: "",
            leasesPath: "", guestName: "windows", displayWidth: 1280, displayHeight: 720,
            installPending: false, memMiB: 4096, cpuCount: 4, networkEnabled: true)
    }

    private func encoded(_ config: VMConfig) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(config)
    }

    func testSaveKeepsUnknownKeysAndTakesKnownKeysOnlyFromTheConfig() throws {
        var config = config()
        XCTAssertTrue(VMLibrary.save(config, rootURL: root))
        let text = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        try Data(text.replacingOccurrences(of: "{\n",
            with: "{\n  \"aNewerBuildsSetting\" : true,\n  \"aNewerBuildsMode\" : \"fast\",\n").utf8).write(to: url)

        config.memMiB = nil; config.cpuCount = 6
        XCTAssertTrue(VMLibrary.save(config, rootURL: root))
        let saved = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        XCTAssertTrue(saved.contains("{\n  \"aNewerBuildsMode\" : \"fast\",\n  \"aNewerBuildsSetting\" : true,\n"))
        XCTAssertEqual(saved.split(separator: "\n").filter { !$0.contains("aNewerBuilds") },
                       String(decoding: try encoded(config), as: UTF8.self).split(separator: "\n"),
                       "Known keys are exactly what this build writes; a cleared one is removed")
    }

    func testWithoutUnknownKeysTheSavedBytesAreTheEncoderBytes() throws {
        let config = config()
        XCTAssertTrue(VMLibrary.save(config, rootURL: root))
        XCTAssertEqual(try Data(contentsOf: url), try encoded(config))
        var changed = config; changed.cpuCount = 2
        XCTAssertTrue(VMLibrary.save(changed, rootURL: root))
        XCTAssertEqual(try Data(contentsOf: url), try encoded(changed))
        for corrupt in ["not json", "[1, 2]"] {
            try Data(corrupt.utf8).write(to: url)
            XCTAssertTrue(VMLibrary.save(config, rootURL: root))
            XCTAssertEqual(try Data(contentsOf: url), try encoded(config), corrupt)
        }
    }
}
