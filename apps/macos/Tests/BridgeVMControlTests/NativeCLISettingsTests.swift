import Foundation
import XCTest
@testable import BridgeVMControl

final class NativeCLISettingsTests: XCTestCase {
    /// Every failure said to check the VM ID, even when the ID was right and vm.json was damaged.
    func testUnreadableSettingsNameTheActualProblem() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let entry = root.appendingPathComponent("dev-vm")
        try FileManager.default.createDirectory(at: entry, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func message(_ id: String) -> String {
            var text = ""
            XCTAssertThrowsError(try NativeCLISettings(rootURL: root, id: id)) { error in
                guard case NativeCLIError.unavailable(let reason) = error else { return XCTFail("\(error) exits 1") }
                text = reason
            }
            return text
        }
        XCTAssertThrowsError(try NativeCLISettings(rootURL: root, id: "dev-mv")) { error in
            guard case NativeCLIError.unknownID("dev-mv") = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(message("dev-vm"), "Cannot open vm.json as a regular file.")
        try Data("{\"name\": ".utf8).write(to: entry.appendingPathComponent("vm.json"))
        let damaged = message("dev-vm")
        XCTAssertTrue(damaged.hasPrefix("Cannot read this VM’s vm.json: "), damaged)
        XCTAssertFalse(damaged.contains("VM ID"), damaged)
    }

    func testSavedSettingsPreserveFalseAndOmitUnsetOrPrivateValues() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let id = "개발-vm".decomposedStringWithCanonicalMapping
        let entry = root.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: entry, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let options = try NativeCLIOptions.parse(arguments: ["--library", root.path, "settings", id, "--json"])
        XCTAssertEqual(options.command, .settings(id))
        XCTAssertTrue(options.json)
        let file = entry.appendingPathComponent("vm.json")
        var saved = VMConfig(id: "other", name: "private", displayName: "private", backendKind: "hvf-engine",
            bundlePath: "/private/bundle", runnerPath: "", launchSpecPath: "", handoffPath: "",
            sshKeyPath: "/private/key", sshUser: "private", leasesPath: "", guestName: "private",
            displayWidth: 1280, displayHeight: 800, memMiB: 8192, cpuCount: 6, networkEnabled: false,
            experimental3DAllowed: true, hardwareCursor: false, clipboardSyncEnabled: false,
            durableDiskWritesEnabled: true, microphoneEnabled: false, openGuestLinksOnMac: false,
            guestResolution: "1920x1080", commandKeyMode: "windows", sharedFolderHostPath: "/private/share")
        func read(sharedFolderConfigured: Bool = false) throws -> [String: Any] {
            let data = try JSONEncoder().encode(saved)
            try data.write(to: file)
            let settings = try NativeCLISettings(rootURL: root, id: id)
            let json = try JSONEncoder().encode(settings)
            XCTAssertFalse(String(decoding: json, as: UTF8.self).contains("private"))
            XCTAssertFalse(settings.text.contains("private"))
            XCTAssertEqual(try Data(contentsOf: file), data)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: entry.path), ["vm.json"])
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
            XCTAssertFalse(fields.keys.contains { $0.hasSuffix("Path") })
            XCTAssertEqual(fields["sharedFolderConfigured"] as? Bool, sharedFolderConfigured)
            XCTAssertTrue(settings.text.contains("Shared folder configured: \(sharedFolderConfigured ? "yes" : "no")"))
            XCTAssertEqual(settings.text.contains("Discard changes at shutdown: on"), saved.rollbackEnabled == true)
            XCTAssertEqual(fields["rollbackEnabled"] as? Bool, saved.rollbackEnabled)
            XCTAssertEqual(fields["secondDisplayEnabled"] as? Bool, saved.secondDisplayEnabled)
            XCTAssertEqual(fields["gamepadEnabled"] as? Bool, saved.gamepadEnabled)
            XCTAssertEqual(fields["cameraEnabled"] as? Bool, saved.cameraEnabled)
            XCTAssertEqual(fields["libraryScreenPreviewEnabled"] as? Bool, saved.libraryScreenPreview != nil)
            if let preview = saved.libraryScreenPreview {
                XCTAssertFalse(String(decoding: json, as: UTF8.self).contains(preview.uuidString))
                XCTAssertFalse(settings.text.contains(preview.uuidString))
            }
            return fields
        }
        let value = try read()
        XCTAssertEqual(value["schema"] as? String, "bridgevm.app-settings.v1")
        XCTAssertEqual(value["scope"] as? String, "saved-configuration")
        XCTAssertEqual(Array(try XCTUnwrap(value["vmID"] as? String).utf8), Array("개발-vm".utf8))
        XCTAssertEqual(value["memoryMiB"] as? Int, 8192)
        XCTAssertEqual(value["cpuCount"] as? Int, 6)
        XCTAssertEqual(value["guestResolution"] as? String, "1920x1080")
        XCTAssertEqual(value["commandKeyMode"] as? String, "windows")
        for key in ["experimental3DAllowed", "durableDiskWritesEnabled"] { XCTAssertEqual(value[key] as? Bool, true, key) }
        for key in ["networkEnabled", "hardwareCursor", "clipboardSyncEnabled", "microphoneEnabled", "openGuestLinksOnMac"] {
            XCTAssertEqual(value[key] as? Bool, false, key)
        }
        XCTAssertEqual(value["dataDiskCount"] as? Int, 0)
        XCTAssertEqual(value["portForwardCount"] as? Int, 0)
        XCTAssertNil(value["portForwards"])
        XCTAssertNil(value["installerISOConfigured"])
        saved.bootMode = HvfLinuxGuest.bootMode
        saved.dataDisks = ["data-1.raw", "data-2.raw", "data-1.raw", "/private/ignored"]
        saved.portForwards = "8080:80, private, 2222:22"
        saved.isoPath = "/private/installer.iso"
        let linux = try read()
        XCTAssertEqual(linux["dataDiskCount"] as? Int, 2)
        XCTAssertEqual(linux["portForwardCount"] as? Int, 2)
        XCTAssertEqual(linux["installerISOConfigured"] as? Bool, true)
        let text = try NativeCLISettings(rootURL: root, id: id).text
        XCTAssertTrue(text.contains("Data disks: 2\n  Port forwards: 2 (8080:80, 2222:22)\n  Installer ISO configured: yes"))
        XCTAssertEqual(linux["portForwards"] as? String, "8080:80, 2222:22")
        XCTAssertFalse(text.contains("private"))
        saved.isoPath = nil
        XCTAssertEqual(try read()["installerISOConfigured"] as? Bool, false)
        saved.bootMode = nil
        saved.secondDisplayEnabled = true
        saved.gamepadEnabled = true
        saved.cameraEnabled = true
        saved.libraryScreenPreview = UUID()
        saved.rollbackEnabled = true
        _ = try read()
        saved.rollbackEnabled = false
        // The host path alone above is incomplete. A saved pair counts even before the folder exists.
        saved.sharedFolderHostPath = entry.appendingPathComponent("private-missing-share").path
        saved.sharedFolderGuestPath = "C:\\private-guest"
        XCTAssertEqual(try read(sharedFolderConfigured: true)["sharedFolderDirection"] as? String, "both-ways")
        saved.createSharedFolderOnStart = true
        _ = try read(sharedFolderConfigured: true)
        saved.sharedFolderHostPath = nil
        _ = try read() // guest path alone
        saved.sharedFolderGuestPath = nil
        saved.createSharedFolderOnStart = nil
        XCTAssertNil(try read()["sharedFolderDirection"])
        saved.windowsCopyFolder = .init(hostPath: "/private/source", guestPath: "C:\\private-guest")
        XCTAssertEqual(try read(sharedFolderConfigured: true)["sharedFolderDirection"] as? String, "mac-to-windows")
        saved.additionalWindowsFolders = [.init(hostPath: "/private/extra", guestPath: "C:\\BridgeVM Copies\\private")]
        XCTAssertEqual(try read(sharedFolderConfigured: true)["additionalMacFolderCount"] as? Int, 1)
        saved.additionalWindowsFolders = nil
        saved.windowsCopyFolder = nil
        saved.backendKind = "private"
        saved.guestResolution = "/private/path"
        saved.commandKeyMode = "private"
        saved.cpuCount = nil; saved.memMiB = nil; saved.networkEnabled = nil
        let sparse = try read()
        XCTAssertEqual(sparse["backendKind"] as? String, "unsupported")
        for key in ["cpuCount", "memoryMiB", "networkEnabled", "printToMac", "audioEnabled", "guestResolution", "commandKeyMode",
                    "dataDiskCount", "portForwardCount", "portForwards", "installerISOConfigured"] {
            XCTAssertNil(sparse[key], key)
        }
    }
}
