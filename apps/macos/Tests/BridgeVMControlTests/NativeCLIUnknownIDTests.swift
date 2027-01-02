import XCTest
@testable import BridgeVMControl

/// readiness and the snapshot commands answered a mistyped ID with "Cannot open the VM directory
/// safely.", which reads like a security problem.
final class NativeCLIUnknownIDTests: XCTestCase {
    func testAMistypedIDNamesTheIDAndHowToFindIt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertThrowsError(try NativeLibraryReader.readConfig(rootURL: root, id: "dev-mv")) { error in
            XCTAssertEqual(error.localizedDescription,
                           "No VM has the ID “dev-mv” in this library. Run `bridgevm app list` to find its ID.")
        }
        // inspect said "No native VM configuration found for ID 'dev-mv'."
        XCTAssertThrowsError(try NativeLibraryReader.snapshot(rootURL: root, id: "dev-mv")) { error in
            XCTAssertEqual(error.localizedDescription, NativeLibraryConfigLoader.unknownID("dev-mv"))
        }
        // install answered "BridgeVM isn’t installing this VM." for a request to start one.
        let install = NativeCLIInstall.run(rootURL: root, id: "dev-mv", operation: .install)
        XCTAssertFalse(install.complete)
        XCTAssertEqual(install.unavailableReason, NativeLibraryConfigLoader.unknownID("dev-mv"), "JSON has no path in the reason")
        XCTAssertEqual(install.text, "Windows installation: dev-mv\nNo VM has the ID “dev-mv” in this library. "
            + "Run `bridgevm app list --library '\(install.libraryPath)'` to find its ID.\n")
        for operation in [NativeRuntimeCall.Install.installStatus, .installCancel] {
            let missing = NativeCLIInstall.run(rootURL: root, id: "dev-mv", operation: operation)
            XCTAssertEqual(missing.text, install.text)
            XCTAssertFalse(missing.complete)
        }
        // A display name where the ID goes.
        XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: ["start", "Dev VM"])) { error in
            guard case NativeCLIError.invalid = error else { return XCTFail("\(error) exits 2") }
            XCTAssertEqual(error.localizedDescription, "“Dev VM” isn’t a VM ID. Run `bridgevm app list` to find its ID.")
        }
    }

    /// With --library, `bridgevm app list` alone showed the default library, where the same ID can be another VM.
    func testFindingAnIDStaysInTheSelectedLibrary() throws {
        let library = "/Volumes/Dev's Lab/VMs", option = #" --library '/Volumes/Dev'\''s Lab/VMs'"#
        for (arguments, sentence, ending) in [(["start"], "start needs a VM ID.", "find it."),
                                              (["start", "Dev VM"], "“Dev VM” isn’t a VM ID.", "find its ID.")] {
            for (flags, expected) in [(["--library", library], option), (["--library", VMLibrary.root.path], ""), ([], "")] {
                for ordered in [arguments + flags, flags + arguments] {
                    XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: ordered)) { error in
                        guard case NativeCLIError.invalid(let message) = error else { return XCTFail("\(error) exits 2") }
                        XCTAssertEqual(message, "\(sentence) Run `bridgevm app list\(expected)` to \(ending)")
                    }
                }
            }
        }

        // inspect, settings and readiness print the error; its description stays fit for JSON.
        let plain = "No VM has the ID “dev-mv” in this library. Run `bridgevm app list` to find its ID."
        let selected = "No VM has the ID “dev-mv” in this library. Run `bridgevm app list\(option)` to find its ID."
        let error = NativeCLIError.unknownID("dev-mv")
        XCTAssertEqual(error.localizedDescription, plain)
        XCTAssertEqual(NativeCLI.message(for: error, libraryPath: library), selected)
        XCTAssertEqual(NativeCLI.message(for: error, libraryPath: VMLibrary.root.path), plain)
        // Other errors pass through, even when they quote the same command.
        XCTAssertEqual(NativeCLI.message(for: NativeCLIError.unavailable(plain), libraryPath: library), plain)

        // start: the app sends the plain sentence back.
        let start = NativeCLIRuntimeStart(vmID: "dev-mv", libraryPath: library, appInstanceID: nil, operationID: "1",
                                          started: false, observation: nil, unavailableReason: plain)
        XCTAssertEqual(start.text, "Couldn’t confirm that dev-mv started.\n\(selected)\n")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(start)) as? [String: Any])
        XCTAssertEqual(json["unavailableReason"] as? String, plain)

        // Snapshot and data-disk text names the library; the data-disk JSON fields stay as they were.
        let restore = NativeCLISnapshotResult(command: "restore", vmID: "dev-mv", libraryPath: library, snapshotPath: nil,
                                              complete: false, unavailableReason: plain)
        XCTAssertTrue(restore.text.contains("Reason: \(selected)\n"), restore.text)
        let disks = NativeCLIDataDisks(vmID: "dev-mv", libraryPath: library, unavailableReason: plain, complete: false)
        XCTAssertEqual(disks.text, selected + "\n")
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(disks)) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["schema", "vmID", "unavailableReason", "complete"])
        XCTAssertEqual(fields["unavailableReason"] as? String, plain)
    }

    /// Stopping a VM that isn't running said "Couldn’t confirm that dev-vm stopped." and pointed to
    /// `bridgevm app status` without the ID, which is a usage error.
    func testStoppingAVMThatIsNotRunningSaysSo() {
        let stop = NativeCLIRuntimeStop(vmID: "dev-vm", libraryPath: "/l", target: nil, operationID: nil,
            complete: false, observation: nil, unavailableReason: NativeRuntimeStopRefused.targetUnavailable.reason)
        XCTAssertEqual(stop.text, "dev-vm isn’t running in BridgeVM, so there was nothing to stop.\n")
    }
}
