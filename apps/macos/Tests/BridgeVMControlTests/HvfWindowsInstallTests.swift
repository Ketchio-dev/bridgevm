import XCTest
@testable import BridgeVMControl
@testable import BridgeVMRuntimeIO

final class HvfWindowsInstallTests: XCTestCase {

    // MARK: request persistence

    func testInstallRequestRoundTripsThroughBundleMetadata() throws {
        let temp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: temp) }
        let request = HvfWindowsInstallRequest(
            isoPath: "/tmp/example.iso", diskGiB: 96)
        XCTAssertTrue(request.save(bundlePath: temp.path))
        let loaded = try XCTUnwrap(HvfWindowsInstallRequest.load(bundlePath: temp.path))
        XCTAssertEqual(loaded, request)
    }

    // MARK: plan paths and commands

    func testPlanConfinesInstallMediaToThePrivateBundleStagingDirectory() throws {
        let plan = try makePlan(slug: "win-a")
        XCTAssertEqual(plan.stagingDirectory, plan.bundlePath + "/metadata/hvf-install-staging")
        for path in [plan.stagingTargetPath, plan.stagingVarsPath, plan.stagingEvidenceDir] {
            XCTAssertTrue(path.hasPrefix(plan.stagingDirectory + "/"), path)
        }
    }


    // The app creates the sized target itself; the runner's recreate path only admits /tmp/bridgevm-*.
    func testInstallCommandUsesTheAppCreatedTargetAndRelease() throws {
        let plan = try makePlan(slug: "big", diskGiB: 128)
        let command = plan.installCommand()
        XCTAssertEqual(command.first, "/bin/bash")
        XCTAssertTrue(command.contains("scripts/run-hvf-windows-scripted-install.sh"))
        XCTAssertFalse(command.contains("--fresh-target-size"))
        XCTAssertTrue(command.contains("--release"))
        XCTAssertTrue(command.contains("--skip-build"))
        XCTAssertTrue(command.contains(plan.stagingTargetPath))
    }

    func testSourceBuildPassesEnvironmentNotShellStrings() throws {
        let plan = try makePlan(slug: "plain")
        let source = plan.sourceBuildCommand()
        XCTAssertEqual(source.environment["ISO"], plan.request.isoPath)
        XCTAssertEqual(source.environment["OUT"], plan.files.setupDisk.path)
    }


    // MARK: validation

    func testValidationFailsFastWhenPackagedInstallResourceIsMissing() throws {
        let plan = try makePlan(slug: "missing-resource")
        XCTAssertEqual(
            plan.validationError(),
            WindowsFileFailureFeedback.reinstall)
    }


    // MARK: create factory

    func testCreateWindowsHVFInstallPersistsPendingRequest() throws {
        let temp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: temp) }
        let iso = temp.appendingPathComponent("win.iso")
        try Data(count: 1024).write(to: iso)
        let storage = temp.appendingPathComponent("library", isDirectory: true)
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)

        guard case .created(let config)? = VMLibrary.createWindowsHVFInstall(
            name: "Fresh Windows \(UUID().uuidString.prefix(8))",
            isoPath: iso.path, diskGiB: 64,
            drivers: .synthetic,
            storageDir: storage, persist: false) else { return XCTFail("expected created") }

        XCTAssertEqual(config.backendKind, "hvf-engine")
        XCTAssertEqual(config.installPending, true)
        let decoded = try JSONDecoder().decode(VMConfig.self, from: JSONEncoder().encode(config))
        XCTAssertEqual(decoded.sharedFolderHostPath, FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("BridgeVM Shared Folders/\(config.name)").path)
        XCTAssertEqual(decoded.sharedFolderGuestPath, "C:\\bridgevm-share")
        XCTAssertEqual(decoded.createSharedFolderOnStart, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(decoded.sharedFolderHostPath)))
        let request = try XCTUnwrap(HvfWindowsInstallRequest.load(bundlePath: config.bundlePath))
        XCTAssertEqual(request.diskGiB, 64)
        // Install-pending VMs must not produce a bootable engine config.
        XCTAssertNil(HvfEngineConfig.libraryVM(config))
    }

    func testCreateWindowsHVFInstallHonorsCustomResources() throws {
        let temp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: temp) }
        let iso = temp.appendingPathComponent("win.iso")
        try Data(count: 1024).write(to: iso)
        let storage = temp.appendingPathComponent("library", isDirectory: true)
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)

        guard case .created(let config)? = VMLibrary.createWindowsHVFInstall(
            name: "Big Windows \(UUID().uuidString.prefix(8))",
            isoPath: iso.path, diskGiB: 128,
            drivers: .synthetic,
            storageDir: storage, memMiB: 16384, cpuCount: 8, persist: false) else { return XCTFail("expected created") }
        XCTAssertEqual(config.memMiB, 16384)
        XCTAssertEqual(config.cpuCount, 8)
    }

    func testNetworkToggleReachesWrapperArguments() throws {
        let temp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: temp) }
        let iso = temp.appendingPathComponent("win.iso")
        try Data(count: 1024).write(to: iso)
        let storage = temp.appendingPathComponent("library", isDirectory: true)
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)

        guard case .created(let offline)? = VMLibrary.createWindowsHVFInstall(
            name: "Offline \(UUID().uuidString.prefix(6))",
            isoPath: iso.path, diskGiB: 64,
            drivers: .synthetic,
            storageDir: storage, memMiB: 6144, cpuCount: 4,
            networkEnabled: false, shareClipboard: false, shareFolder: false,
            libraryRoot: storage, persist: false) else { return XCTFail("expected created") }
        XCTAssertEqual(offline.networkEnabled, false)
        var offlineReady = offline
        offlineReady.installPending = false
        let offlineConfig = try XCTUnwrap(HvfEngineConfig.libraryVM(offlineReady))
        XCTAssertFalse(offlineConfig.virtioNet)
        XCTAssertFalse(offlineConfig.clipboardSync)
        XCTAssertNil(offlineConfig.shareHostDir)
        XCTAssertNil(offlineConfig.shareGuestDir)

        guard case .created(let online)? = VMLibrary.createWindowsHVFInstall(
            name: "Online \(UUID().uuidString.prefix(6))",
            isoPath: iso.path, diskGiB: 64,
            drivers: .synthetic,
            storageDir: storage, memMiB: 6144, cpuCount: 4,
            networkEnabled: true, libraryRoot: storage, persist: false) else { return XCTFail("expected created") }
        var onlineReady = online
        onlineReady.installPending = false
        let onlineConfig = try XCTUnwrap(HvfEngineConfig.libraryVM(onlineReady))
        XCTAssertTrue(onlineConfig.virtioNet)
        XCTAssertTrue(onlineConfig.clipboardSync)
        XCTAssertNotNil(onlineConfig.shareHostDir)
    }

    func testLibraryVMDefaultsNetworkOnWhenUnset() throws {
        // Existing VMs (no networkEnabled key) must keep the NIC on.
        let config = VMConfig(
            id: "vm", name: "vm", displayName: "vm", backendKind: "hvf-engine",
            bootMode: "windows-hvf", bundlePath: "/tmp/vm-bundle-\(UUID().uuidString)",
            runnerPath: "", launchSpecPath: "", handoffPath: "", sshKeyPath: "", sshUser: "",
            leasesPath: "", guestName: "vm", displayWidth: 1280, displayHeight: 800,
            installPending: false)
        let engine = try XCTUnwrap(HvfEngineConfig.libraryVM(config))
        XCTAssertTrue(engine.virtioNet)
    }


    // MARK: progress filtering

    @MainActor
    func testSourceActivityMovesPastMountingBeforeSetupFilesAreCopied() {
        let session = HvfWindowsInstallSession(plan: HvfWindowsInstallTestSupport.plan())
        session.stage = .preparingSource
        session.appendLog("[build-src] attaching ISO")
        XCTAssertEqual(session.sourceActivity, "Mounting the installer…")
        session.appendLog("[build-src] ISO mounted at /private/example/iso")
        XCTAssertEqual(session.sourceActivity, "Checking the Windows ISO…")
        session.appendLog("[build-src] creating destination raw /private/example/setup.raw")
        XCTAssertEqual(session.sourceActivity, "Creating the setup disk…")
        session.appendLog("[build-src] copying ISO tree (only what starts Windows PE)")
        XCTAssertEqual(session.sourceActivity, "Copying setup files from the ISO…")
    }

    func testProgressLineFilterKeepsLoadBearingBootLines() {
        XCTAssertTrue(HvfWindowsInstallSession.isProgressLine("BVAGENT READY host=X"))
        XCTAssertTrue(HvfWindowsInstallSession.isProgressLine(
            "NVMe disk written back: /tmp/x.raw"))
        XCTAssertFalse(HvfWindowsInstallSession.isProgressLine("host media: NVMe disk written back: /tmp/x.raw (1 bytes)"))
        XCTAssertFalse(HvfWindowsInstallSession.isProgressLine(
            "hv_vm_create(ipa=40) = 0x0"))
    }

    // MARK: helpers

    private func makePlan(slug: String, diskGiB: Int = 64) throws -> HvfWindowsInstallPlan {
        let temp = try makeTempDir()
        addTeardownBlock { try? FileManager.default.removeItem(at: temp) }
        let iso = temp.appendingPathComponent("win.iso")
        try Data(count: 2048).write(to: iso)
        return HvfWindowsInstallPlan(
            repoRoot: URL(fileURLWithPath: "/repo"),
            bundlePath: temp.appendingPathComponent("bundle").path,
            slug: slug,
            request: HvfWindowsInstallRequest(
                isoPath: iso.path, diskGiB: diskGiB))
    }

    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hvf-install-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

final class LineAccumulatorTests: XCTestCase {
    /// Pipe callbacks deliver arbitrary chunks, so a line split across two
    /// deliveries must emit exactly once, when its newline arrives.
    func testSplitsAcrossChunkBoundariesAndHoldsPartialLines() {
        let accumulator = LineAccumulator()
        XCTAssertEqual(accumulator.append(Data("alpha\nbra".utf8)), ["alpha"])
        XCTAssertEqual(accumulator.append(Data("vo\ncharlie".utf8)), ["bravo"])
        XCTAssertEqual(accumulator.append(Data()), [])
        XCTAssertEqual(accumulator.append(Data("\n".utf8)), ["charlie"])
    }

    /// A burst delivery must return every line in order, and blank lines stay
    /// dropped as the installer log view expects.
    func testDrainsBurstInOrderAndDropsEmptyLines() {
        let accumulator = LineAccumulator()
        var blob = ""
        for index in 0..<2_000 { blob += "line-\(index)\n\n" }
        let lines = accumulator.append(Data(blob.utf8))
        XCTAssertEqual(lines.count, 2_000)
        XCTAssertEqual(lines.first, "line-0")
        XCTAssertEqual(lines.last, "line-1999")
        XCTAssertEqual(accumulator.append(Data()), [])
    }
}
