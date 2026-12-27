import XCTest
@testable import BridgeVMControl
@testable import BridgeVMRuntimeIO

final class HvfEngineConfigTests: XCTestCase {
    func testReadinessSeparatesLaunchAndReleaseBlockers() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let wrapper = root.appendingPathComponent("scripts/run-hvf-windows-installed-boot.sh")
        let runner = root.appendingPathComponent("target/release/examples/hvf_gic_boot_probe")
        let disk = root.appendingPathComponent("windows.raw")
        let vars = root.appendingPathComponent("vars.fd")
        try FileManager.default.createDirectory(at: wrapper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: runner.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\n".write(to: wrapper, atomically: true, encoding: .utf8)
        for file in [runner, root.appendingPathComponent("target/release/hvf-runner")] {
            try "#!/bin/sh\n".write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        try Data([1]).write(to: disk)
        FileManager.default.createFile(atPath: vars.path, contents: nil)
        let handle = try FileHandle(forWritingTo: vars)
        try handle.truncate(atOffset: 64 * 1024 * 1024)
        try handle.close()
        let config = HvfEngineConfig(
            targetDiskPath: disk.path, uefiVarsPath: vars.path,
            evidenceDir: root.appendingPathComponent("evidence").path,
            watchdogMs: nil, ramMiB: 6144, smpCpus: 4, clipboardSync: true,
            shareHostDir: nil, shareGuestDir: nil, virtioNet: true,
            virtioGpu3d: true, nvmeBufferedIO: true,
            ctlFilePath: root.appendingPathComponent("hvf.ctl").path
        )

        let report = config.readiness(repoRoot: root)

        XCTAssertTrue(report.launchReady, "\(report.launchBlockers)")
        XCTAssertTrue(report.releaseBlockers.contains { $0.code == "secure-boot-live-receipt" })
        XCTAssertFalse(report.releaseBlockers.contains { $0.code == "durable-suspend" })
        XCTAssertTrue(report.releaseBlockers.contains { $0.code == "gpu-live-receipt" })
    }

    func testReadinessFailsClosedForMutableMediaAndRunner() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let config = HvfEngineConfig(
            targetDiskPath: root.appendingPathComponent("missing.raw").path,
            uefiVarsPath: root.appendingPathComponent("missing.fd").path,
            evidenceDir: root.appendingPathComponent("evidence").path,
            watchdogMs: nil, ramMiB: 6144, smpCpus: 4, clipboardSync: true,
            shareHostDir: nil, shareGuestDir: nil, virtioNet: true,
            virtioGpu3d: false, nvmeBufferedIO: true,
            ctlFilePath: root.appendingPathComponent("hvf.ctl").path
        )

        let report = config.readiness(repoRoot: root)

        XCTAssertFalse(report.launchReady)
        XCTAssertTrue(report.launchBlockers.contains { $0.code == "target-disk-missing" })
    }

    func testLibraryWindowsVMBuildsTurnkeyControlConfiguration() {
        let vm = VMConfig(
            id: "win11", name: "Windows 11", displayName: "Windows 11",
            backendKind: "hvf-engine", bootMode: "windows-hvf",
            bundlePath: "/library/win11/bundle.vmbridge", runnerPath: "",
            launchSpecPath: "", handoffPath: "", sshKeyPath: "", sshUser: "",
            leasesPath: "", guestName: "win11", displayWidth: 1280, displayHeight: 800,
            installPending: false, isoPath: nil, diskPath: "/custom/windows.raw",
            memMiB: 8192, cpuCount: 8
        )

        let config = HvfEngineConfig.libraryVM(vm)

        XCTAssertEqual(config?.targetDiskPath, "/custom/windows.raw")
        XCTAssertEqual(config?.uefiVarsPath, "/library/win11/bundle.vmbridge/metadata/hvf-vars.fd")
        XCTAssertEqual(config?.evidenceDir, "/library/win11/bundle.vmbridge/logs/hvf")
        XCTAssertEqual(config?.ctlFilePath, "/library/win11/bundle.vmbridge/metadata/hvf.ctl")
        XCTAssertEqual(config?.ramMiB, 8192)
        XCTAssertEqual(config?.smpCpus, 8)
        XCTAssertEqual(config?.virtioNet, true)
        XCTAssertTrue(config?.virtioGpu3d == false && config?.nvmeBufferedIO == false)
        XCTAssertEqual(config?.vtpmStateDir, "/library/win11/bundle.vmbridge/metadata/vtpm")
        XCTAssertEqual(config?.vtpmKeyID, "win11")
        XCTAssertNil(config?.watchdogMs)
    }

    func testLibraryConfigurationRejectsNonHVFVM() {
        let vm = VMConfig(
            id: "linux", name: "Linux", displayName: "Linux", backendKind: "fast-vz",
            bootMode: "direct-kernel", bundlePath: "/library/linux", runnerPath: "",
            launchSpecPath: "", handoffPath: "", sshKeyPath: "", sshUser: "",
            leasesPath: "", guestName: "linux", displayWidth: 1280, displayHeight: 800
        )
        XCTAssertNil(HvfEngineConfig.libraryVM(vm))
    }

    func testLaunchManifestMatchesTheRuntimeContract() throws {
        var cfg = HvfEngineConfig(targetDiskPath: "/vm/win.raw",
                                  uefiVarsPath: "/vm/vars.fd",
                                  evidenceDir: "/tmp/evidence",
                                  watchdogMs: nil,
                                  ramMiB: 8192,
                                  smpCpus: 6,
                                  clipboardSync: false,
                                  shareHostDir: nil,
                                  shareGuestDir: nil,
                                  virtioNet: false,
                                  virtioGpu3d: false,
                                  nvmeBufferedIO: false,
                                  ctlFilePath: "/tmp/evidence/ctl")
        cfg.targetDiskPath = "/vm/My \"VM\"\\ x\ny/win.raw"
        // The names bridgevm-hvf-runtime's LaunchManifest reads.
        let object = try JSONSerialization.jsonObject(with: cfg.launchManifestJSON()) as? NSDictionary
        XCTAssertEqual(object, ["version": 1, "disk": cfg.targetDiskPath, "uefi_vars": "/vm/vars.fd",
                                "ram_mib": 8192, "vcpus": 6])
    }

    func testPartialShareDoesNotEmitShareArguments() {
        let cfg = HvfEngineConfig(targetDiskPath: "t",
                                  uefiVarsPath: "v",
                                  evidenceDir: "e",
                                  watchdogMs: 1,
                                  ramMiB: 4096,
                                  smpCpus: 1,
                                  clipboardSync: false,
                                  shareHostDir: "/host",
                                  shareGuestDir: nil,
                                  virtioNet: false,
                                  virtioGpu3d: false,
                                  nvmeBufferedIO: false,
                                  ctlFilePath: "c")
        let args = cfg.runnerArguments(manifestPath: "m", runnerPath: "r", firmwareCodePath: "f", probePath: "p")
        XCTAssertFalse(args.contains { $0.hasPrefix("--agent-share") })
    }

    private func value(after flag: String, in args: [String]) -> String? {
        guard let index = args.firstIndex(of: flag), args.indices.contains(index + 1) else { return nil }
        return args[index + 1]
    }
}

private struct TestVTPMKeyProvider: VTPMStateKeyProviding {
    var key = Data((0..<32).map(UInt8.init))
    func stateKey(for stableVMID: String, allowCreation: Bool) throws -> Data { key }
}

private final class RecordingVTPMKeyProvider: VTPMStateKeyProviding {
    var allowCreation: Bool?
    func stateKey(for stableVMID: String, allowCreation: Bool) throws -> Data {
        self.allowCreation = allowCreation
        return Data(repeating: 7, count: 32)
    }
}

private final class InMemoryVTPMKeyStore: VTPMStateKeyManaging {
    var keys: [String: Data] = [:]

    func stateKey(for stableVMID: String, allowCreation: Bool) throws -> Data {
        if let key = keys[stableVMID] { return key }
        guard allowCreation else { throw VTPMStateSecurityError.missingKeyForExistingState }
        let key = Data(repeating: 0xa5, count: KeychainVTPMStateKeyStore.keyLength)
        keys[stableVMID] = key
        return key
    }

    func replaceStateKey(_ key: Data, for stableVMID: String) throws {
        keys[stableVMID] = key
    }

    func deleteStateKey(for stableVMID: String) throws {
        keys[stableVMID] = nil
    }
}

final class VTPMStateSecurityTests: XCTestCase {
    /// The key handoff every runtime launch builds (VTPMRuntimeKey, then the one-shot pipe).
    private func processInput(for config: HvfEngineConfig, provider: VTPMStateKeyProviding) throws -> VTPMProcessKeyInput? {
        try VTPMRuntimeKey.withKey(for: config, provider: provider) { key in try key.map { try VTPMProcessKeyInput(key: $0) } }
    }

    func testKeyInputUsesOneShotBinaryPipe() throws {
        let config = HvfEngineConfig(
            targetDiskPath: "target", uefiVarsPath: "vars", evidenceDir: "evidence",
            watchdogMs: nil, ramMiB: 4096, smpCpus: 4, clipboardSync: false,
            shareHostDir: nil, shareGuestDir: nil, virtioNet: false,
            virtioGpu3d: false, nvmeBufferedIO: false, ctlFilePath: "control",
            vtpmStateDir: "state", vtpmKeyID: "stable-vm"
        )
        let input = try XCTUnwrap(processInput(
            for: config,
            provider: TestVTPMKeyProvider()
        ))
        let output = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/cat")
        process.standardOutput = output
        input.attach(to: process)

        try process.run()
        try output.fileHandleForWriting.close()
        try input.deliverAfterLaunch()
        let received = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(received, Data((0..<32).map(UInt8.init)))
    }

    func testWrongLengthKeyFailsBeforeProcessLaunch() {
        let config = HvfEngineConfig(
            targetDiskPath: "target", uefiVarsPath: "vars", evidenceDir: "evidence",
            watchdogMs: nil, ramMiB: 4096, smpCpus: 4, clipboardSync: false,
            shareHostDir: nil, shareGuestDir: nil, virtioNet: false,
            virtioGpu3d: false, nvmeBufferedIO: false, ctlFilePath: "control",
            vtpmStateDir: "state", vtpmKeyID: "stable-vm"
        )

        XCTAssertThrowsError(try processInput(
            for: config,
            provider: TestVTPMKeyProvider(key: Data(repeating: 1, count: 31))
        )) { error in
            XCTAssertEqual(error as? VTPMStateSecurityError, .invalidKeyLength(31))
        }
    }

    func testUnreadableStateDirectoryFailsClosedBeforeKeyLookup() throws {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: temp.path)
            try? FileManager.default.removeItem(at: temp)
        }
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        try Data("persistent TPM state".utf8).write(to: temp.appendingPathComponent("tpm2-00.permall"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: temp.path)
        let provider = RecordingVTPMKeyProvider()
        let config = HvfEngineConfig(
            targetDiskPath: "target", uefiVarsPath: "vars", evidenceDir: "evidence",
            watchdogMs: nil, ramMiB: 4096, smpCpus: 4, clipboardSync: false,
            shareHostDir: nil, shareGuestDir: nil, virtioNet: false,
            virtioGpu3d: false, nvmeBufferedIO: false, ctlFilePath: "control",
            vtpmStateDir: temp.path, vtpmKeyID: "stable-vm"
        )

        XCTAssertThrowsError(try processInput(for: config, provider: provider))
        XCTAssertNil(provider.allowCreation)
    }

    func testNonDirectoryStatePathFailsClosedBeforeKeyLookup() throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        try Data("not a directory".utf8).write(to: temp)
        let provider = RecordingVTPMKeyProvider()
        let config = HvfEngineConfig(
            targetDiskPath: "target", uefiVarsPath: "vars", evidenceDir: "evidence",
            watchdogMs: nil, ramMiB: 4096, smpCpus: 4, clipboardSync: false,
            shareHostDir: nil, shareGuestDir: nil, virtioNet: false,
            virtioGpu3d: false, nvmeBufferedIO: false, ctlFilePath: "control",
            vtpmStateDir: temp.path, vtpmKeyID: "stable-vm"
        )

        XCTAssertThrowsError(try processInput(for: config, provider: provider))
        XCTAssertNil(provider.allowCreation)
    }

    func testExistingStateForbidsSilentReplacementKeyCreation() throws {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        try Data("persistent TPM state".utf8).write(to: temp.appendingPathComponent("tpm2-00.permall"))
        let provider = RecordingVTPMKeyProvider()
        let config = HvfEngineConfig(
            targetDiskPath: "target", uefiVarsPath: "vars", evidenceDir: "evidence",
            watchdogMs: nil, ramMiB: 4096, smpCpus: 4, clipboardSync: false,
            shareHostDir: nil, shareGuestDir: nil, virtioNet: false,
            virtioGpu3d: false, nvmeBufferedIO: false, ctlFilePath: "control",
            vtpmStateDir: temp.path, vtpmKeyID: "stable-vm"
        )

        _ = try processInput(for: config, provider: provider)

        XCTAssertEqual(provider.allowCreation, false)
    }
}

final class VTPMIdentityLifecycleTests: XCTestCase {
    func testPrivateRecoveryFileCreationRejectsExistingFileAndSymlink() throws {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        let existing = temp.appendingPathComponent("existing")
        try Data("original".utf8).write(to: existing)
        XCTAssertThrowsError(try VTPMStateSecurity.createPrivateFile(Data("replacement".utf8), at: existing))
        XCTAssertEqual(try Data(contentsOf: existing), Data("original".utf8))

        let target = temp.appendingPathComponent("target")
        let link = temp.appendingPathComponent("link")
        try Data("target".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertThrowsError(try VTPMStateSecurity.createPrivateFile(Data("secret".utf8), at: link))
        XCTAssertEqual(try Data(contentsOf: target), Data("target".utf8))
    }

    func testPrivateRecoveryFileIsMode600AtCreation() throws {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        let output = temp.appendingPathComponent("secret")

        try VTPMStateSecurity.createPrivateFile(Data("secret".utf8), at: output)

        XCTAssertEqual(try Data(contentsOf: output), Data("secret".utf8))
        XCTAssertEqual(
            (try FileManager.default.attributesOfItem(atPath: output.path)[.posixPermissions] as? NSNumber)?.intValue,
            0o600
        )
    }

    func testEncryptedRecoveryRoundTripRequiresMatchingState() throws {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let state = temp.appendingPathComponent("vtpm", isDirectory: true)
        let package = temp.appendingPathComponent("recovery.bridgevm-vtpm")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try Data("encrypted-state".utf8).write(to: state.appendingPathComponent("tpm2-00.permall"))
        let originalKey = Data((0..<32).map(UInt8.init))
        let store = InMemoryVTPMKeyStore()
        store.keys["win11"] = originalKey
        let lifecycle = VTPMIdentityLifecycle(keyStore: store)

        let exported = try lifecycle.exportRecovery(
            stableVMID: "win11",
            stateDirectory: state,
            destination: package,
            now: Date(timeIntervalSince1970: 1_700_000_000)
        )
        store.keys["win11"] = nil
        try lifecycle.restoreRecovery(
            stableVMID: "win11",
            stateDirectory: state,
            packageURL: package,
            recoveryCode: exported.recoveryCode
        )

        XCTAssertEqual(store.keys["win11"], originalKey)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: package.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testRecoveryRejectsAStateFromAnotherSnapshot() throws {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let state = temp.appendingPathComponent("vtpm", isDirectory: true)
        let package = temp.appendingPathComponent("recovery.bridgevm-vtpm")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let stateFile = state.appendingPathComponent("tpm2-00.permall")
        try Data("first".utf8).write(to: stateFile)
        let store = InMemoryVTPMKeyStore()
        store.keys["win11"] = Data(repeating: 7, count: 32)
        let lifecycle = VTPMIdentityLifecycle(keyStore: store)
        let exported = try lifecycle.exportRecovery(
            stableVMID: "win11", stateDirectory: state, destination: package
        )
        try Data("second".utf8).write(to: stateFile)

        XCTAssertThrowsError(try lifecycle.restoreRecovery(
            stableVMID: "win11",
            stateDirectory: state,
            packageURL: package,
            recoveryCode: exported.recoveryCode
        )) { error in
            guard case VTPMIdentityLifecycleError.stateFingerprintMismatch = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
    }

    /// Each boot seals the TPM state again under the same key, so a package kept as a backup no longer has its fingerprint.
    func testRecoveryPackageStillRestoresTheKeyAfterTheVMBootedAgain() throws {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let state = temp.appendingPathComponent("vtpm", isDirectory: true)
        let package = temp.appendingPathComponent("recovery.bridgevm-vtpm")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let stateFile = state.appendingPathComponent("tpm2-00.permall")
        try SealedVTPMState.first.write(to: stateFile)
        let store = VTPMDeletionTestKeyStore()
        store.keys["win11"] = SealedVTPMState.key
        let lifecycle = VTPMIdentityLifecycle(keyStore: store)
        let exported = try lifecycle.exportRecovery(stableVMID: "win11", stateDirectory: state, destination: package)
        store.keys = [:]
        try SealedVTPMState.later.write(to: stateFile)
        try lifecycle.restoreRecovery(stableVMID: "win11", stateDirectory: state, packageURL: package,
                                      recoveryCode: exported.recoveryCode)
        XCTAssertEqual(store.keys, ["win11": SealedVTPMState.key])
        XCTAssertEqual(try Data(contentsOf: stateFile), SealedVTPMState.later)

        store.keys = [:]
        let writes = store.calls.filter { $0 == "replace win11" }.count
        func failure(_ package: URL, _ code: String, vm: String = "win11") -> VTPMIdentityLifecycleError? {
            do { try lifecycle.restoreRecovery(stableVMID: vm, stateDirectory: state, packageURL: package, recoveryCode: code) }
            catch { return error as? VTPMIdentityLifecycleError }
            return nil
        }

        for (name, sealed) in SealedVTPMState.refused {
            try sealed.write(to: stateFile)
            guard case .stateFingerprintMismatch = failure(package, exported.recoveryCode) else {
                XCTFail("accepted: \(name)"); continue
            }
        }
        try FileManager.default.removeItem(at: stateFile)
        guard case .stateFingerprintMismatch = failure(package, exported.recoveryCode) else { return XCTFail("no state") }

        try SealedVTPMState.later.write(to: stateFile)
        let wrongCode = Data(repeating: 1, count: 32).base64EncodedString()
        guard case .invalidRecoveryPackage = failure(package, wrongCode) else { return XCTFail("wrong code") }
        guard case .vmIdentityMismatch = failure(package, exported.recoveryCode, vm: "other") else { return XCTFail("other VM") }
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: package)) as? [String: String])
        fields["stateFingerprint"] = try lifecycle.stateFingerprint(at: state)
        let damaged = temp.appendingPathComponent("damaged")
        try JSONSerialization.data(withJSONObject: fields).write(to: damaged)
        guard case .invalidRecoveryPackage = failure(damaged, exported.recoveryCode) else { return XCTFail("damaged package") }
        XCTAssertEqual(store.calls.filter { $0 == "replace win11" }.count, writes, "no key is written before the proof")
    }

    /// A suspended VM whose key is gone can't resume, so its key must be restorable; anything else waits.
    @MainActor
    func testASuspendedVMTakesItsMissingKeyBack() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(); defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let suspended = HvfSuspend.stateURL(bundlePath: saved.bundlePath)
        try FileManager.default.createDirectory(at: suspended.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("state".utf8).write(to: suspended)
        XCTAssertTrue(session.isSuspended)

        for kind in [HvfRuntimeMutationKind.vtpmReset, .vtpmRecoveryExport, .snapshot, .diskGrow, .dataDiskExport, .dataDiskImport] {
            XCTAssertNil(session.reserveRuntimeMutation(kind: kind), "\(kind)")
        }
        let reservation = try XCTUnwrap(session.reserveRuntimeMutation(kind: .vtpmRecoveryRestore))
        XCTAssertTrue(session.validateRuntimeMutation(reservation))
        if case .refused = session.requestGUIStart(configuration: session.config) {} else { XCTFail("resumed during the restore") }
        session.finishRuntimeMutation(reservation)
        XCTAssertTrue(session.isSuspended)
    }

    func testResetArchivesOldStateAndDeviceLocalKeyInsteadOfDiscardingThem() throws {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let state = temp.appendingPathComponent("vtpm", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try Data("old-state".utf8).write(to: state.appendingPathComponent("tpm2-00.permall"))
        let oldKey = Data(repeating: 9, count: 32)
        let store = InMemoryVTPMKeyStore()
        store.keys["win11"] = oldKey
        let lifecycle = VTPMIdentityLifecycle(keyStore: store)

        let result = try lifecycle.resetIdentity(
            stableVMID: "win11",
            stateDirectory: state,
            now: Date(timeIntervalSince1970: 1_700_000_000),
            nonce: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        )

        XCTAssertNil(store.keys["win11"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: state.path), [])
        let archive = try XCTUnwrap(result.archivedStatePath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: archive + "/tpm2-00.permall"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.receiptPath))
        XCTAssertTrue(store.keys.contains { $0.key.hasPrefix("win11.archive.") && $0.value == oldKey })
    }

    func testAResetThatCannotArchiveTheStateLeavesTheStateAndItsKeyInPlace() throws {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let state = temp.appendingPathComponent("vtpm", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let stateFile = state.appendingPathComponent("tpm2-00.permall")
        try Data("old-state".utf8).write(to: stateFile)
        // The archive name is already taken, so the state is never moved.
        try FileManager.default.createDirectory(
            at: temp.appendingPathComponent("vtpm-archive-1700000000-11111111", isDirectory: true),
            withIntermediateDirectories: true)
        let oldKey = Data(repeating: 9, count: 32)
        let store = InMemoryVTPMKeyStore()
        store.keys["win11"] = oldKey

        XCTAssertThrowsError(try VTPMIdentityLifecycle(keyStore: store).resetIdentity(
            stableVMID: "win11",
            stateDirectory: state,
            now: Date(timeIntervalSince1970: 1_700_000_000),
            nonce: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        ))

        XCTAssertEqual(try Data(contentsOf: stateFile), Data("old-state".utf8))
        XCTAssertEqual(store.keys, ["win11": oldKey])
    }
}

final class HvfHostKeyCommandTests: XCTestCase {
    func testMapsHostNavigationAndEditingKeys() {
        let cases: [(String, HvfHostKeyCommand)] = [
            ("\u{1b}", .key("esc")), ("\u{7f}", .key("backspace")),
            ("\u{f728}", .key("delete")), ("\u{f700}", .key("up")),
            ("\u{f701}", .key("down")), ("\u{f702}", .key("left")),
            ("\u{f703}", .key("right")), ("\u{f729}", .key("home")),
            ("\u{f72b}", .key("end")), ("\u{f72c}", .key("pageup")),
            ("\u{f72d}", .key("pagedown")), ("\t", .key("tab")),
            ("\r", .key("enter"))
        ]
        for (characters, expected) in cases {
            XCTAssertEqual(HvfHostKeyCommand.resolve(characters: characters), expected)
        }
    }

    func testMapsTextAndSecureAttentionWhileIgnoringHostShortcuts() {
        XCTAssertEqual(HvfHostKeyCommand.resolve(characters: "A"), .text("A"))
        XCTAssertEqual(HvfHostKeyCommand.resolve(
            characters: "\u{7f}", modifiers: [.control, .option]
        ), .key("ctrl+alt+delete"))
        XCTAssertEqual(HvfHostKeyCommand.resolve(characters: "c", modifiers: .command), .ignored)
        XCTAssertEqual(HvfHostKeyCommand.resolve(characters: "", modifiers: []), .ignored)
    }
}

final class HvfEngineSessionPathTests: XCTestCase {
    func testFindsRepositoryAncestorAndHonorsValidOverride() throws {
        let temp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let discoveredRoot = temp.appendingPathComponent("discovered", isDirectory: true)
        let overrideRoot = temp.appendingPathComponent("override", isDirectory: true)
        let nested = discoveredRoot.appendingPathComponent("apps/macos/.build/debug", isDirectory: true)
        try makeWrapper(at: discoveredRoot)
        try makeWrapper(at: overrideRoot)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)

        let discovered = HvfEngineSession.defaultRepoRoot(
            currentDirectoryPath: nested.path,
            environment: [:],
            executablePath: nil,
            resourcePath: nil
        )
        XCTAssertEqual(discovered.path, discoveredRoot.resolvingSymlinksInPath().path)

        let overridden = HvfEngineSession.defaultRepoRoot(
            currentDirectoryPath: nested.path,
            environment: ["BRIDGEVM_REPO_ROOT": overrideRoot.path],
            executablePath: nil,
            resourcePath: nil
        )
        XCTAssertEqual(overridden.path, overrideRoot.resolvingSymlinksInPath().path)
    }

    @MainActor
    func testAttachedRuntimeCannotUseOwnedStopOrWriteItsControlChannel() throws {
        let temp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let evidence = temp.appendingPathComponent("evidence", isDirectory: true)
        let ctl = temp.appendingPathComponent("metadata/hvf.ctl")
        try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: ctl.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "BVAGENT READY host=WIN11 t=10\nBVAGENT SERVICE start t=20\n".write(
            to: evidence.appendingPathComponent("run.log"), atomically: true, encoding: .utf8
        )
        try Data().write(to: ctl)
        let config = HvfEngineConfig(
            targetDiskPath: temp.appendingPathComponent("windows.raw").path,
            uefiVarsPath: temp.appendingPathComponent("vars.fd").path,
            evidenceDir: evidence.path,
            watchdogMs: nil,
            ramMiB: 6144,
            smpCpus: 4,
            clipboardSync: true,
            shareHostDir: nil,
            shareGuestDir: nil,
            virtioNet: true,
            virtioGpu3d: true,
            nvmeBufferedIO: true,
            ctlFilePath: ctl.path
        )
        let session = HvfEngineSession(config: config, repoRoot: temp) { _ in true }

        XCTAssertTrue(session.attachToRunningVM())
        XCTAssertEqual(session.connectionState, .connected(host: "WIN11"))

        XCTAssertEqual(session.stopOwned(expectedToken: UUID()), .notOwned)
        XCTAssertEqual(session.connectionState, .connected(host: "WIN11"))
        XCTAssertEqual(try String(contentsOf: ctl, encoding: .utf8), "")
        XCTAssertFalse(session.events.contains(.unknown("graceful guest shutdown requested")))
    }

    /// An attached session has no Process handle, so liveness costs a pgrep
    /// fork/exec. Measured on this machine that is ~100 ms, the same as the
    /// poll interval, so it must not run on every poll.
    func testAttachedLivenessIsThrottledWellBelowThePollInterval() {
        let pollInterval: TimeInterval = 0.1
        XCTAssertGreaterThanOrEqual(HvfAttachedLivenessSchedule.interval, pollInterval * 5)

        let now = Date()
        let next = HvfAttachedLivenessSchedule.next(after: now)
        XCTAssertFalse(HvfAttachedLivenessSchedule.isDue(now: now, next: next))
        XCTAssertFalse(HvfAttachedLivenessSchedule.isDue(now: now.addingTimeInterval(pollInterval), next: next))
        XCTAssertTrue(HvfAttachedLivenessSchedule.isDue(now: next, next: next))
        XCTAssertTrue(HvfAttachedLivenessSchedule.isDue(now: next.addingTimeInterval(0.001), next: next))
    }

    /// Attaching already probes the process, and the first poll follows within
    /// milliseconds, so it must not probe again.
    @MainActor
    func testAttachDoesNotProbeTheProcessTwiceInARow() throws {
        let temp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let evidence = temp.appendingPathComponent("evidence", isDirectory: true)
        try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
        let config = HvfEngineConfig(
            targetDiskPath: temp.appendingPathComponent("windows.raw").path,
            uefiVarsPath: temp.appendingPathComponent("vars.fd").path,
            evidenceDir: evidence.path,
            watchdogMs: nil, ramMiB: 6144, smpCpus: 4, clipboardSync: true,
            shareHostDir: nil, shareGuestDir: nil, virtioNet: true, virtioGpu3d: true,
            nvmeBufferedIO: true, ctlFilePath: temp.appendingPathComponent("hvf.ctl").path
        )
        var probes = 0
        let session = HvfEngineSession(config: config, repoRoot: temp) { _ in
            probes += 1
            return true
        }

        // attachToRunningVM probes once, then startPolling runs poll() inline.
        // That inline poll must reuse the answer rather than fork pgrep again.
        XCTAssertTrue(session.attachToRunningVM())
        XCTAssertEqual(probes, 1)

        // An arbitrary token is rejected from retained ownership state alone;
        // refusing an attached runtime must not perform another process probe.
        XCTAssertEqual(session.stopOwned(expectedToken: UUID()), .notOwned)
        XCTAssertEqual(probes, 1)
    }

    @MainActor
    func testRunnerArgumentsCarryTheFullShippingConfiguration() {
        var cfg = HvfEngineConfig(targetDiskPath: "/vm/win.raw",
                                  uefiVarsPath: "/vm/vars.fd",
                                  evidenceDir: "/tmp/evidence",
                                  watchdogMs: nil,
                                  ramMiB: 6144,
                                  smpCpus: 4,
                                  clipboardSync: true,
                                  shareHostDir: "/host/share",
                                  shareGuestDir: "C:/BVShare",
                                  virtioNet: true,
                                  virtioGpu3d: true,
                                  nvmeBufferedIO: true,
                                  ctlFilePath: "/tmp/evidence/ctl")
        cfg.vtpmStateDir = "/vm/vtpm"
        cfg.vtpmKeyID = "vm-slug"
        let args = cfg.runnerArguments(
            manifestPath: "/tmp/evidence/launch-manifest.json",
            runnerPath: "/bundle/hvf-runner",
            firmwareCodePath: "/bundle/firmware/code.fd",
            probePath: "/bundle/target/release/examples/hvf_gic_boot_probe")
        XCTAssertEqual(args, [
            "/bundle/hvf-runner",
            "--launch-spec", "/tmp/evidence/launch-manifest.json",
            "--helper", "/bundle/target/release/examples/hvf_gic_boot_probe",
            "--helper-firmware", "/bundle/firmware/code.fd",
            "--helper-agent-control", "/tmp/evidence/ctl",
            "--helper-evidence-dir", "/tmp/evidence",
            "--virtio-gpu-3d",
            "--virtio-gpu-device-id", "1050",
            "--nvme-buffered-io",
            "--virtio-net",
            "--helper-hda",
            "--agent-clipboard-sync",
            "--agent-share-host", "/host/share",
            "--agent-share-guest", "C:/BVShare",
            "--agent-share-ms", "2000",
            "--agent-share-max-kb", "16777216",
            "--helper-vtpm-state", "/vm/vtpm",
            "--owned-runtime-stdio"
        ])
        // App mode: no watchdog flag at all -- hvf-runner treats absence as
        // the no-watchdog product session, so a stray default here would
        // silently re-arm a 900s kill.
        XCTAssertFalse(args.contains("--watchdog-ms"))
    }

    @MainActor
    func testTextInputPreservesPrintableASCIIAndChunksLongCommands() throws {
        let temp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        let input = temp.appendingPathComponent("input.ctl")
        try Data().write(to: input)
        let config = HvfEngineConfig(
            targetDiskPath: temp.appendingPathComponent("windows.raw").path,
            uefiVarsPath: temp.appendingPathComponent("vars.fd").path,
            evidenceDir: temp.path,
            watchdogMs: nil,
            ramMiB: 6144,
            smpCpus: 4,
            clipboardSync: true,
            shareHostDir: nil,
            shareGuestDir: nil,
            virtioNet: true,
            virtioGpu3d: true,
            nvmeBufferedIO: true,
            ctlFilePath: temp.appendingPathComponent("hvf.ctl").path
        )
        let session = HvfEngineSession(config: config, repoRoot: temp) { _ in false }

        // Printable ASCII goes over HID, split at the guest's 32-byte token
        // cap. (A mixed string routes entirely through the clipboard instead
        // -- covered by HvfTextInputPlanTests. This test predated that change
        // and, never having been run, kept asserting the old split-and-drop
        // behavior; running it under the shim found the drift as an index
        // crash at lines[1].)
        session.sendText("Ab c!@?," + String(repeating: "x", count: 32))

        let lines = try String(contentsOf: input, encoding: .utf8)
            .split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines[0], "KEY text-hex:4162206321403f2c" + String(repeating: "78", count: 24))
        XCTAssertEqual(lines[1], "KEY text-hex:" + String(repeating: "78", count: 8))
    }

    @MainActor
    func testSpecialKeyInputWritesNamedHIDActions() throws {
        let temp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        let input = temp.appendingPathComponent("input.ctl")
        try Data().write(to: input)
        let config = HvfEngineConfig(
            targetDiskPath: "target", uefiVarsPath: "vars", evidenceDir: temp.path,
            watchdogMs: nil, ramMiB: 6144, smpCpus: 4, clipboardSync: true,
            shareHostDir: nil, shareGuestDir: nil, virtioNet: true, virtioGpu3d: true,
            nvmeBufferedIO: true, ctlFilePath: temp.appendingPathComponent("hvf.ctl").path
        )
        let session = HvfEngineSession(config: config, repoRoot: temp) { _ in false }

        for key in ["esc", "backspace", "delete", "left", "up", "down", "right", "ctrl+alt+delete"] {
            session.sendKey(key)
        }

        XCTAssertEqual(
            try String(contentsOf: input, encoding: .utf8),
            "KEY esc\nKEY backspace\nKEY delete\nKEY left\nKEY up\nKEY down\nKEY right\nKEY ctrl+alt+delete\n"
        )
    }

    @MainActor
    func testLiveInputHandleReseeksAfterConsumerCompaction() throws {
        let temp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let input = temp.appendingPathComponent("input.ctl")
        try Data().write(to: input)
        let config = HvfEngineConfig(
            targetDiskPath: "target", uefiVarsPath: "vars", evidenceDir: temp.path,
            watchdogMs: nil, ramMiB: 6144, smpCpus: 4, clipboardSync: true,
            shareHostDir: nil, shareGuestDir: nil, virtioNet: true, virtioGpu3d: true,
            nvmeBufferedIO: true, ctlFilePath: temp.appendingPathComponent("hvf.ctl").path
        )
        let session = HvfEngineSession(config: config, repoRoot: temp) { _ in false }
        session.sendKey("esc")

        let consumer = try FileHandle(forWritingTo: input)
        try consumer.truncate(atOffset: 0)
        try consumer.close()
        session.sendKey("delete")

        XCTAssertEqual(try String(contentsOf: input, encoding: .utf8), "KEY delete\n")
        let size = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: input.path)[.size] as? NSNumber
        )
        XCTAssertEqual(size.uint64Value, 11)
    }

    @MainActor
    func testLiveInputWriteFailureIsReportedOnceUntilRecovery() throws {
        let temp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let invalidEvidence = temp.appendingPathComponent("evidence-file")
        try Data("not a directory".utf8).write(to: invalidEvidence)
        let config = HvfEngineConfig(
            targetDiskPath: "target", uefiVarsPath: "vars", evidenceDir: invalidEvidence.path,
            watchdogMs: nil, ramMiB: 6144, smpCpus: 4, clipboardSync: true,
            shareHostDir: nil, shareGuestDir: nil, virtioNet: true, virtioGpu3d: true,
            nvmeBufferedIO: true, ctlFilePath: temp.appendingPathComponent("hvf.ctl").path
        )
        let session = HvfEngineSession(config: config, repoRoot: temp) { _ in false }

        session.sendKey("esc")
        session.sendKey("delete")

        let failures = session.events.filter { event in
            if case let .unknown(message) = event {
                return message.hasPrefix("live input write failed:")
            }
            return false
        }
        XCTAssertEqual(failures.count, 1)
    }

    @MainActor
    func testControlInputRejectsMultilineWithoutWritingChannel() throws {
        let temp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        let ctl = temp.appendingPathComponent("hvf.ctl")
        let config = HvfEngineConfig(
            targetDiskPath: "target", uefiVarsPath: "vars", evidenceDir: temp.path,
            watchdogMs: nil, ramMiB: 6144, smpCpus: 4, clipboardSync: true,
            shareHostDir: nil, shareGuestDir: nil, virtioNet: true, virtioGpu3d: true,
            nvmeBufferedIO: true, ctlFilePath: ctl.path
        )
        let session = HvfEngineSession(config: config, repoRoot: temp) { _ in false }

        XCTAssertFalse(session.sendCtl("one\ntwo"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ctl.path))
        XCTAssertTrue(session.events.contains(.unknown(
            "control command rejected: \(HvfGuestCommandError.multiline.message)"
        )))
    }


    private func makeWrapper(at root: URL) throws {
        let scripts = root.appendingPathComponent("scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        let wrapper = scripts.appendingPathComponent("run-hvf-windows-installed-boot.sh")
        try "#!/usr/bin/env bash\n".write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
    }
}

#if canImport(AppKit)
final class HvfDisplayCoordinatesTests: XCTestCase {
    func testAspectFitCoordinatesRejectLetterboxAndMapCorners() {
        let view = CGSize(width: 1000, height: 1000)
        let image = CGSize(width: 1280, height: 800)
        XCTAssertNil(HvfDisplayCoordinates.absolutePointer(
            location: CGPoint(x: 500, y: 100), viewSize: view, imageSize: image
        ))
        XCTAssertEqual(
            HvfDisplayCoordinates.absolutePointer(
                location: CGPoint(x: 0, y: 187.5), viewSize: view, imageSize: image
            )?.x,
            0
        )
        let bottomRight = HvfDisplayCoordinates.absolutePointer(
            location: CGPoint(x: 1000, y: 812.5), viewSize: view, imageSize: image
        )
        XCTAssertEqual(bottomRight?.x, 32_767)
        XCTAssertEqual(bottomRight?.y, 32_767)
    }
}
#endif

final class BvAgentEventTests: XCTestCase {
    func testParserExtractsReadyAndServiceTiming() {
        let events = BvAgentEvent.parse(lines: [
            "BVAGENT READY host=WIN11 v3-share2 t=42",
            "BVAGENT SERVICE start t=50",
            "BVAGENT SERVICE alive t=75",
            "BVAGENT SERVICE overdue ctl awaiting-reply=true t=90"
        ])
        XCTAssertEqual(events, [
            .ready(host: "WIN11 v3-share2", tMs: 42),
            .serviceStart(tMs: 50),
            .aliveHeartbeat(tMs: 75),
            .overdue(kind: "ctl", awaitingReply: true, tMs: 90)
        ])
    }

    func testParserMapsLegacyServiceTimeoutToNonfatalOverdueEvent() {
        XCTAssertEqual(
            BvAgentEvent.parse(lines: ["BVAGENT SERVICE timeout CLIPGET t=90"]),
            [.overdue(kind: "CLIPGET", awaitingReply: false, tMs: 90)]
        )
    }

    func testParserGroupsCommandOutput() {
        let events = BvAgentEvent.parse(lines: [
            "BVAGENT CMD whoami exit=0",
            "desktop-abc\\user",
            "second line",
            "BVAGENT END whoami"
        ])
        XCTAssertEqual(events, [.commandOutput(label: "whoami", body: "desktop-abc\\user\nsecond line")])
    }

    /// The probe prints each line of guest text after `| ` (guest_text.rs guest_lines): inside a command it can
    /// neither end it nor raise a notice, and the body reads without the prefix, as an older helper's does.
    func testGuestTextCannotEndACommandOrRaiseANotice() {
        let events = BvAgentEvent.parse(lines: [
            "BVAGENT CMD c exit=0",
            "| BVAGENT END c",
            "| BVSTORAGE durability-failed",
            "| ",
            "BVAGENT END c",
            "| BVSTORAGE final-save-failed", // a share listing row or a serial line
            "BVAGENT CMD old exit=0",
            "BVDISPLAY target=1920x1080 result=0",
            "BVAGENT END old"
        ])
        XCTAssertEqual(events, [
            .commandOutput(label: "c", body: "BVAGENT END c\nBVSTORAGE durability-failed\n"),
            .unknown("| BVSTORAGE final-save-failed"),
            .commandOutput(label: "old", body: "BVDISPLAY target=1920x1080 result=0")
        ])
    }

    func testParserExtractsClipboardAndShareEvents() {
        let events = BvAgentEvent.parse(lines: [
            "BVAGENT CLIPSYNC host->guest bytes=12 t=101",
            "BVAGENT CLIPSYNC guest->host bytes=13 t=102",
            "BVAGENT SHARE host->guest notes.txt bytes=5 t=201",
            "BVAGENT SHARE guest->host report.txt bytes=7 t=202",
            "BVAGENT SHARE del host->guest old.txt t=203"
        ])
        XCTAssertEqual(events, [
            .clipSync(direction: .hostToGuest, bytes: 12, tMs: 101),
            .clipSync(direction: .guestToHost, bytes: 13, tMs: 102),
            .shareEvent(kind: .hostToGuest, path: "notes.txt", bytes: 5, tMs: 201),
            .shareEvent(kind: .guestToHost, path: "report.txt", bytes: 7, tMs: 202),
            .shareEvent(kind: .delete, path: "old.txt", bytes: nil, tMs: 203)
        ])
    }
}


final class TailOffsetReaderTests: XCTestCase {
    func testReadsAppendsAndResetsAfterTruncation() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("run.log")
        try "one\n".write(to: file, atomically: true, encoding: .utf8)

        let reader = TailOffsetReader()
        XCTAssertEqual(reader.readNewLines(from: file), ["one"])

        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("two\npartial".utf8))
        try handle.close()
        XCTAssertEqual(reader.readNewLines(from: file), ["two"])

        let handle2 = try FileHandle(forWritingTo: file)
        try handle2.seekToEnd()
        try handle2.write(contentsOf: Data("-done\n".utf8))
        try handle2.close()
        XCTAssertEqual(reader.readNewLines(from: file), ["partial-done"])

        try "reset\n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(reader.readNewLines(from: file), ["reset"])
    }

    /// Draining consumes only through the last newline, so a trailing partial
    /// line has to survive in the buffer while everything before it is
    /// returned exactly once, CRLF stripped and blank lines preserved.
    func testDrainsManyLinesAtOnceAndKeepsTrailingPartial() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("run.log")

        var blob = ""
        for index in 0..<500 { blob += "line-\(index)\r\n" }
        blob += "\n"
        blob += "tail-without-newline"
        try blob.write(to: file, atomically: true, encoding: .utf8)

        let reader = TailOffsetReader()
        let lines = reader.readNewLines(from: file)
        XCTAssertEqual(lines.count, 501)
        XCTAssertEqual(lines.first, "line-0")
        XCTAssertEqual(lines[499], "line-499")
        XCTAssertEqual(lines[500], "")
        XCTAssertEqual(reader.readNewLines(from: file), [])

        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("-finished\n".utf8))
        try handle.close()
        XCTAssertEqual(reader.readNewLines(from: file), ["tail-without-newline-finished"])
    }

    /// A run.log can carry a byte sequence that is not valid UTF-8. Lossy
    /// decoding keeps the surrounding lines readable; returning nothing for
    /// the line would drop guest output the operator is watching for.
    func testInvalidUTF8DoesNotDropSurroundingLines() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("run.log")

        var data = Data("before\n".utf8)
        data.append(contentsOf: [0x62, 0xFF, 0xFE, 0x64, 0x0A])
        data.append(contentsOf: Data("after\n".utf8))
        try data.write(to: file)

        let lines = TailOffsetReader().readNewLines(from: file)
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines[0], "before")
        XCTAssertEqual(lines[2], "after")
        XCTAssertTrue(lines[1].hasPrefix("b"))
        XCTAssertTrue(lines[1].hasSuffix("d"))
    }
}

final class HvfWindowsBackendTests: XCTestCase {
    func testGuestCommandValidationRejectsProtocolBreakingInput() {
        XCTAssertEqual(try? HvfGuestCommand.normalize("  whoami  ").get(), "whoami")
        XCTAssertEqual(
            HvfGuestCommand.normalize("one\ntwo").failure,
            .multiline
        )
        XCTAssertEqual(
            HvfGuestCommand.normalize(String(repeating: "x", count: HvfGuestCommand.maximumBytes + 1)).failure,
            .tooLong(actual: HvfGuestCommand.maximumBytes + 1, maximum: HvfGuestCommand.maximumBytes)
        )
    }

    func testPathDerivation() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cfg = makeConfig(bundlePath: dir.appendingPathComponent("bundle.vmbridge").path)
        let backend = HvfWindowsBackend(cfg, processIsRunning: { _ in true })

        XCTAssertEqual(backend.targetDiskPath, cfg.bundlePath + "/disks/hvf-target.raw")
        XCTAssertEqual(backend.uefiVarsPath, cfg.bundlePath + "/metadata/hvf-vars.fd")
        XCTAssertEqual(backend.evidenceDir, cfg.bundlePath + "/logs/hvf")
        XCTAssertEqual(backend.ctlFilePath, cfg.bundlePath + "/metadata/hvf.ctl")
    }

    private func makeTempDir() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeConfig(bundlePath: String, diskPath: String? = nil) -> VMConfig {
        VMConfig(id: "win-hvf", name: "Win HVF", displayName: "Windows Preview", backendKind: "hvf-engine",
                 bootMode: "windows-hvf", bundlePath: bundlePath, runnerPath: "", launchSpecPath: "",
                 handoffPath: "", sshKeyPath: "", sshUser: "", leasesPath: "",
                 guestName: "win-hvf", displayWidth: 1280, displayHeight: 800,
                 diskPath: diskPath, memMiB: 4096, cpuCount: 1)
    }
}

final class HvfCommandReplyReaderTests: XCTestCase {
    func testConsumesAppendedReplyIncrementallyIncludingPartialLines() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("run.log")
        try Data("old log\n".utf8).write(to: log)
        let reader = HvfCommandReplyReader(command: "foo", offset: 8)

        let handle = try FileHandle(forWritingTo: log)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("BVAGENT CMD foo exit=7\nfirst\nsec".utf8))
        XCTAssertNil(reader.readReply(from: log))
        try handle.write(contentsOf: Data("ond\nBVAGENT END foo\n".utf8))
        try handle.close()

        let reply = try XCTUnwrap(reader.readReply(from: log))
        XCTAssertEqual(reply.output, "first\nsecond")
        XCTAssertEqual(reply.code, 7)
    }

    func testResetsAfterLogTruncation() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("run.log")
        try Data(repeating: 120, count: 100).write(to: log)
        let reader = HvfCommandReplyReader(command: "foo", offset: 100)
        try Data("BVAGENT CMD foo exit=0\nok\nBVAGENT END foo\n".utf8).write(to: log, options: .atomic)

        let reply = try XCTUnwrap(reader.readReply(from: log))
        XCTAssertEqual(reply.output, "ok")
        XCTAssertEqual(reply.code, 0)
    }

    /// Guest lines after the probe's `| `: a printed END is output, and the output reads without the prefix.
    func testReadsGuestLinesWithoutTheirPrefix() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("run.log")
        try Data("BVAGENT CMD foo exit=0\n| disk_bytes 42\r\n| BVAGENT END foo\n| \nBVAGENT END foo\n".utf8).write(to: log)

        let reply = try XCTUnwrap(HvfCommandReplyReader(command: "foo", offset: 0).readReply(from: log))
        XCTAssertEqual(reply.output, "disk_bytes 42\nBVAGENT END foo\n")
        XCTAssertEqual(reply.code, 0)
    }

    func testBoundsLargeGuestReplyWhileStillFindingEndMarker() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("run.log")
        let payload = (0..<100).map { "line-\($0)-" + String(repeating: "x", count: 40) }.joined(separator: "\n")
        let contents = "BVAGENT CMD bounded exit=0\n\(payload)\nBVAGENT END bounded\n"
        try Data(contents.utf8).write(to: log)
        let reader = HvfCommandReplyReader(command: "bounded", offset: 0, outputLimitBytes: 128)

        let reply = try XCTUnwrap(reader.readReply(from: log))

        XCTAssertEqual(reply.code, 0)
        XCTAssertTrue(reply.output.hasPrefix("[Some output omitted]\n"))
        XCTAssertTrue(reply.output.contains("line-99-"))
        XCTAssertFalse(reply.output.contains("line-0-"))
        XCTAssertLessThan(reply.output.utf8.count, 200)
    }
}

private extension Result {
    var failure: Failure? {
        guard case let .failure(error) = self else { return nil }
        return error
    }
}
