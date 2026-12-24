import Foundation
import XCTest
@testable import BridgeVMControl

private struct LibraryStartupRecoveryInterruption: Error {}

struct LibraryStartupRecoveryFixture {
    let root: URL
    let library: URL
    let plan: HvfWindowsInstallPlan
    let disk = Data(repeating: 0x41, count: 4096)
    let vars = Data(repeating: 0x31, count: 8192)
    var files: HvfWindowsInstallFiles { plan.files }

    init() throws {
        root = LibraryDeletionTestDirectory.temporary.resolvingSymlinksInPath()
            .appendingPathComponent("startup-recovery-" + UUID().uuidString)
        library = root.appendingPathComponent("library")
        let bundle = root.appendingPathComponent("bundle")
        let config = VMConfig(id: "owned", name: "Owned", displayName: "Owned", backendKind: "hvf-engine",
            bootMode: "iso-efi", bundlePath: bundle.path, runnerPath: "/unused", launchSpecPath: "/unused",
            handoffPath: "/unused", sshKeyPath: "/unused", sshUser: "fixture", leasesPath: "/unused",
            guestName: "fixture", displayWidth: 1280, displayHeight: 720, installPending: true,
            memMiB: 4096, cpuCount: 4, networkEnabled: false, experimental3DAllowed: false)
        let request = HvfWindowsInstallRequest(isoPath: root.appendingPathComponent("never-opened.iso").path,
            diskGiB: 64, injectViogpu3d: false)
        plan = HvfWindowsInstallPlan(repoRoot: root, libraryRoot: library, bundlePath: bundle.path,
            slug: config.slug, request: request)
        try FileManager.default.createDirectory(atPath: plan.stagingDirectory, withIntermediateDirectories: true)
        XCTAssertTrue(VMLibrary.save(config, rootURL: library))
        XCTAssertTrue(request.save(bundlePath: bundle.path))
    }

    func stageInterruption() throws {
        try disk.write(to: URL(fileURLWithPath: plan.stagingTargetPath))
        try vars.write(to: URL(fileURLWithPath: plan.stagingVarsPath))
        // Past the seeding: the scan's own seeder needs a real Windows disk.
        XCTAssertThrowsError(try HvfWindowsInstallFinalization.finalize(plan: plan,
            secureBootSeeder: HvfWindowsInstallStagingFixture.seeder,
            checkpoint: { if FileManager.default.fileExists(atPath: files.disk.path) { throw LibraryStartupRecoveryInterruption() } }))
    }

    func clean() { try? FileManager.default.removeItem(at: root) }
}
