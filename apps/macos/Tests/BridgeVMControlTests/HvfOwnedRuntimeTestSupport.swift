import Foundation
import XCTest
@testable import BridgeVMControl

final class HvfOwnedRuntimeKeys: VTPMStateKeyProviding {
    var requests = 0
    func stateKey(for stableVMID: String, allowCreation: Bool) throws -> Data {
        requests += 1
        XCTAssertTrue(allowCreation)
        return Data(repeating: 0x42, count: 32) // Synthetic transport bytes; no vTPM state is opened.
    }
}

@MainActor
final class HvfOwnedRuntimeFixture {
    let root: URL
    let keys = HvfOwnedRuntimeKeys()
    var child: Process?
    var launches = 0, lookups = 0
    var existingRuntime = false
    var config: HvfEngineConfig

    init(readyForLaunch: Bool = true, encrypted: Bool = false) throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("owned-runtime-" + UUID().uuidString)
        self.root = root
        config = HvfEngineConfig(targetDiskPath: root.appendingPathComponent("synthetic.raw").path,
            uefiVarsPath: root.appendingPathComponent("synthetic-vars.fd").path,
            evidenceDir: root.appendingPathComponent("evidence").path,
            watchdogMs: nil, ramMiB: 1024, smpCpus: 1, clipboardSync: false,
            shareHostDir: nil, shareGuestDir: nil, virtioNet: false, audioEnabled: false,
            virtioGpu3d: false, nvmeBufferedIO: false, ctlFilePath: root.appendingPathComponent("control").path)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if readyForLaunch {
            try Data([0]).write(to: URL(fileURLWithPath: config.targetDiskPath))
            FileManager.default.createFile(atPath: config.uefiVarsPath, contents: nil)
            let vars = try FileHandle(forWritingTo: URL(fileURLWithPath: config.uefiVarsPath))
            try vars.truncate(atOffset: 64 * 1024 * 1024)
            try vars.close()
            for name in ["scripts/run-hvf-windows-installed-boot.sh", "target/release/examples/hvf_gic_boot_probe"] {
                let url = root.appendingPathComponent(name)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("owned readiness marker; never executed\n".utf8).write(to: url)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            }
        }
        if encrypted {
            config.vtpmStateDir = root.appendingPathComponent("absent-synthetic-vtpm").path
            config.vtpmKeyID = "owned-fixture"
            config.swtpmBin = root.appendingPathComponent("scripts/run-hvf-windows-installed-boot.sh").path
        }
    }

    /// A session whose launches are counted and refused.
    func session() -> HvfEngineSession {
        HvfEngineSession(config: config, repoRoot: root, processLaunch: { [self] _ in
            launches += 1
            throw CocoaError(.executableNotLoadable)
        }, processIsRunning: { [self] _ in lookups += 1; return existingRuntime }, vtpmKeyProvider: keys)
    }

    func clean() {
        XCTAssertFalse(child?.isRunning == true)
        if child?.isRunning != true { try? FileManager.default.removeItem(at: root) }
    }
}
