import XCTest
@testable import BridgeVMControl

final class WindowsHVFProductPolicyTests: XCTestCase {
    func testInstallOwnsISO() throws {
        let temp = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let iso = temp.appendingPathComponent("selected.iso")
        let contents = Data(repeating: 0xa5, count: 1024)
        try contents.write(to: iso)
        let storage = temp.appendingPathComponent("library", isDirectory: true)
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        guard case .created(let config)? = VMLibrary.createWindowsHVFInstall(
            name: "E2E \(UUID().uuidString.prefix(8))", isoPath: iso.path,
            diskGiB: 64, drivers: .synthetic,
            storageDir: storage, persist: false) else { return XCTFail("expected created") }
        let request = try XCTUnwrap(HvfWindowsInstallRequest.load(bundlePath: config.bundlePath))
        XCTAssertEqual(request.isoPath, config.bundlePath + "/disks/installer.iso")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: request.isoPath)), contents)
        try FileManager.default.removeItem(at: iso)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: request.isoPath)), contents)
        XCTAssertEqual(config.experimental3DAllowed, false)

        let plan = HvfWindowsInstallPlan(repoRoot: temp, libraryRoot: storage, bundlePath: config.bundlePath,
                                         slug: config.slug, request: request)
        try FileManager.default.removeItem(atPath: request.isoPath)
        XCTAssertEqual(plan.validationError(),
                       "BridgeVM can’t read this VM’s Windows ISO. Create a new VM with the Windows 11 Arm ISO, or restore this VM’s ISO to disks/installer.iso in the VM’s folder and choose Try Again.")
    }

    func testReadyInstallAndImportStayThreeDOff() throws {
        let temp = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let iso = temp.appendingPathComponent("selected.iso")
        try Data(count: 1024).write(to: iso)
        let storage = temp.appendingPathComponent("library", isDirectory: true)
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        guard case .created(var installed)? = VMLibrary.createWindowsHVFInstall(
            name: "3D Off \(UUID().uuidString.prefix(8))", isoPath: iso.path,
            diskGiB: 64, drivers: .synthetic,
            storageDir: storage, persist: false) else { return XCTFail("expected created") }
        installed.installPending = false
        try assertThreeDOff(try XCTUnwrap(HvfEngineConfig.libraryVM(installed)))

        let disk = temp.appendingPathComponent("installed.raw")
        let vars = temp.appendingPathComponent("vars.fd")
        try Data([1]).write(to: disk)
        XCTAssertTrue(FileManager.default.createFile(atPath: vars.path, contents: Data()))
        let varsHandle = try FileHandle(forWritingTo: vars)
        try varsHandle.truncate(atOffset: VMLibrary.windowsHVFVarsBytes)
        try varsHandle.close()
        let imported = try FirstRunImport.register(
            .init(displayName: "Imported", diskPath: disk.path, varsPath: vars.path, memMiB: 4096, cpuCount: 2),
            slug: "imported", libraryRoot: storage, snapshotHelper: HvfMediaImportTestSupport.helper)
        XCTAssertNotEqual(imported.experimental3DAllowed, true)
        try assertThreeDOff(try XCTUnwrap(HvfEngineConfig.libraryVM(imported)))
    }

    func testInstallUsesBundledVarsSeedWithoutTemplateArgument() throws {
        let temporary = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let output = temporary.appendingPathComponent("vars.fd")
        try HvfWindowsBootSeed.writeBundledSeed(to: output.path)
        XCTAssertEqual(try Data(contentsOf: output), try HvfWindowsBootSeed.bundledSeed())

        let request = HvfWindowsInstallRequest(
            isoPath: "/private/tmp/windows.iso", diskGiB: 64)
        let plan = HvfWindowsInstallPlan(
            repoRoot: URL(fileURLWithPath: "/app/Contents/Resources"),
            bundlePath: "/private/tmp/vm.bundle", slug: "product-e2e", request: request)
        XCTAssertFalse(plan.installCommand().contains("--vars-template"))
    }

    func testAnotherISODriverOrRecipeMakesNewSetupFiles() throws {
        let temp = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let iso = temp.appendingPathComponent("windows.iso")
        let script = temp.appendingPathComponent("scripts/build-hvf-windows-scripted-source.sh")
        let drivers = temp.appendingPathComponent("bundle/metadata/windows-guest-payload.tsv")
        for folder in [script, drivers] {
            try FileManager.default.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        var keys: Set<String> = []
        for file in [iso, script, drivers] {
            try Data("changed \(file.lastPathComponent)".utf8).write(to: file)
            keys.insert(HvfWindowsInstallPlan(repoRoot: temp, bundlePath: temp.appendingPathComponent("bundle").path, slug: "recipe",
                request: .init(isoPath: iso.path, diskGiB: 64)).sourceCacheKey)
        }
        XCTAssertEqual(keys.count, 3)
    }

    private func assertThreeDOff(_ config: HvfEngineConfig) throws {
        XCTAssertFalse(config.virtioGpu3d)
        let runner = config.runnerArguments(
            manifestPath: "/tmp/launch.json", runnerPath: "/tmp/runner",
            firmwareCodePath: "/tmp/code.fd", probePath: "/tmp/probe")
        for forbidden in ["--virtio-gpu-3d", "--virtio-gpu-device-id", "1050", "virgl"] {
            XCTAssertFalse(runner.contains(forbidden))
        }
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridgevm-product-policy-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
