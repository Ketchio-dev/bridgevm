import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class NativeCLILinuxISOSettingTests: XCTestCase {
    func testInstallerRequiresOneAbsoluteFileOrAnExplicitDetach() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        let file = fixture.root.appendingPathComponent("private image=1.iso")
        try Data([1]).write(to: file)
        let link = fixture.root.appendingPathComponent("link.iso")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let arg = "installer-iso=" + file.path
        let traversal = "\(fixture.root.path)/../\(fixture.root.lastPathComponent)/\(file.lastPathComponent)"
        for bad in [["installer-iso="], ["=installer-iso=none"], ["installer-iso=./file.iso"], ["installer-iso=" + traversal],
                    ["installer-iso=" + link.path], ["installer-iso=" + fixture.root.path], [arg, arg], [arg, "name=Test"]] {
            XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: ["set", "linux"] + bad)) {
                XCTAssertFalse($0.localizedDescription.contains(fixture.root.path))
            }
        }
    }

    func testCLIInspectsTheReplacementAndSavesOnlyTheLinuxInstaller() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), root = fixture.root
        defer { HvfOpenFilesAtLaunch.resetForTests(); fixture.clean() }
        HvfOpenFilesAtLaunch.resetForTests(); HvfOpenFilesAtLaunch.libraryDidStart()
        var vm = fixture.config("linux")
        vm.bootMode = HvfLinuxGuest.bootMode
        vm.isoPath = root.appendingPathComponent("offline.iso").path
        fixture.save(vm)
        let media = HvfMediaLeaseSession.finalMediaPaths(vm)
        for path in [media.disk, media.vars] {
            let url = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: url)
        }
        let model = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(model.hvfRuntimeDetailSession(for: vm))
        session.guiStartWorker = { _ in XCTFail("Unexpected start"); return .init(result: .refused("No launches")) }
        let owner = try NativeRuntimeControlTestSupport.owner(model)
        defer { owner.close() }
        let id = vm.slug, registration = fixture.registration(vm)
        func set(_ value: String) async throws -> NativeCLISetPreference {
            let options = try NativeCLIOptions.parse(arguments: ["set", id, "installer-iso=" + value, "--json"])
            guard case let .set(_, setting) = options.command else { throw CocoaError(.fileReadUnknown) }
            let result = await Task.detached { NativeCLISetPreference.run(rootURL: root, id: id, setting: setting) }.value
            let json = String(decoding: try NativeRuntimeSocket.encode(result), as: UTF8.self)
            XCTAssertFalse((result.text + json).contains(root.path))
            return result
        }
        let linux = root.appendingPathComponent("Linux ARM=개발.iso")
        try FileManager.default.moveItem(at: image(root, "ARM", boot: "bootaa64.efi"), to: linux)
        let windows = try image(root, "Windows", boot: "bootaa64.efi", windows: true)
        let pc = try image(root, "Intel", boot: "bootx64.efi")
        let before = try Data(contentsOf: registration)
        let originalDigest = try NativeRuntimeConfigurationIdentity.digest(config: vm)
        XCTAssertEqual(model.setPreference(vmID: id, savedDigest: originalDigest, .installerISO(windows.path)), .invalidInstallerISO)
        for path in [windows.path, pc.path, media.disk] {
            let refused = try await set(path)
            XCTAssertEqual(refused.unavailableReason, "invalidInstallerISO")
            XCTAssertEqual(try Data(contentsOf: registration), before)
        }
        let bytes = try Data(contentsOf: linux)
        let attached = try await set(linux.path)
        XCTAssertEqual(attached.changed, true, attached.text)
        vm.isoPath = linux.path
        XCTAssertEqual(try NativeLibraryReader.readConfig(rootURL: root, id: id), vm)
        XCTAssertEqual(session.config.installerISO, linux.path)
        let saved = try Data(contentsOf: registration)
        let repeated = try await set(linux.path)
        XCTAssertTrue(repeated.complete, repeated.text)
        XCTAssertEqual(repeated.changed, false)
        XCTAssertEqual(try Data(contentsOf: registration), saved)
        XCTAssertEqual(try Data(contentsOf: linux), bytes)

        // A different disc can appear at the inspected path before the owner handles the save.
        let inspected = try XCTUnwrap(NativeRuntimeSetting.InstallerFile(linux.path))
        try FileManager.default.removeItem(at: linux)
        try FileManager.default.moveItem(at: pc, to: linux)
        let digest = try NativeRuntimeConfigurationIdentity.digest(config: vm)
        XCTAssertEqual(model.setPreference(vmID: id, savedDigest: digest, .installerISO(linux.path, inspected: inspected)),
                       .invalidInstallerISO)
        let replaced = try await set(linux.path)
        XCTAssertEqual(replaced.unavailableReason, "invalidInstallerISO")
        XCTAssertEqual(try Data(contentsOf: registration), saved)
        try FileManager.default.removeItem(at: linux)
        let detached = try await set("none")
        XCTAssertEqual(detached.changed, true, detached.text)
        XCTAssertNil(session.config.installerISO)
        XCTAssertNil(try NativeLibraryReader.readConfig(rootURL: root, id: id).isoPath)
        XCTAssertFalse(session.hasActiveRuntimeWork)
    }

    private func image(_ root: URL, _ name: String, boot: String, windows: Bool = false) throws -> URL {
        let source = root.appendingPathComponent(name), iso = root.appendingPathComponent(name + ".iso")
        for path in ["efi/boot/" + boot] + (windows ? ["sources/install.wim"] : []) {
            let file = source.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: file)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = ["makehybrid", "-quiet", "-iso", "-joliet", "-udf", "-o", iso.path, source.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
        return iso
    }
}
