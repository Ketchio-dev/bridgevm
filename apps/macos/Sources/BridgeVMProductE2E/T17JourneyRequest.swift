import Foundation

/// What the ISO install (T17) and installed-disk import (T19) lanes share.
protocol T17JourneyRequest {
    var jobID: String { get }
    var commit: String { get }
    var lane: Int { get }
    var nonce: String { get }
    var vmSlug: String { get }
    var laneRoot: String { get }
    var appBundlePath: String { get }
    var appExecutablePath: String { get }
    var libraryRootPath: String { get }
    var sharePath: String { get }
    var diskPath: String { get }
    var varsPath: String { get }
    var snapshotPath: String { get }
    var guestEvidencePath: String { get }
}

extension T17JourneyRequest {
    var bundlePath: String { bundle.path }
    var bundle: URL { URL(fileURLWithPath: diskPath).deletingLastPathComponent().deletingLastPathComponent() }
    var runLog: URL { bundle.appendingPathComponent("logs/hvf/run.log") }
    var prefix: String { String(nonce.prefix(12)) }

    /// The lane's library and share, with the challenge files and guest scripts the journey uses.
    func prepareLane(fileManager: FileManager) throws {
        for path in [libraryRootPath, sharePath] {
            try fileManager.createDirectory(atPath: path, withIntermediateDirectories: false)
        }
        let share = URL(fileURLWithPath: sharePath)
        try Data("bridgevm-t17-share-v1\n\(nonce)\n".utf8)
            .write(to: share.appendingPathComponent("t17-\(prefix).txt"), options: [.withoutOverwriting])
        try Data("브리지VM T17 클립보드 왕복 v1\n\(nonce)\n".utf8)
            .write(to: share.appendingPathComponent("t17-clipboard-host-\(prefix).txt"), options: [.withoutOverwriting])
        for name in ["bv-product-e2e-launch.ps1", "bv-product-e2e.ps1"] {
            try fileManager.copyItem(at: URL(fileURLWithPath: appBundlePath)
                .appendingPathComponent("Contents/Resources/scripts/win-assets/\(name)"), to: share.appendingPathComponent(name))
        }
    }

    func launchApplication(log name: String, arguments: [String]) throws -> Process {
        let log = URL(fileURLWithPath: laneRoot).appendingPathComponent(name)
        try Data().write(to: log, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: log), process = Process()
        process.executableURL = URL(fileURLWithPath: appExecutablePath)
        process.arguments = ["--e2e-library-root", libraryRootPath] + arguments
        process.standardOutput = handle; process.standardError = handle
        do { try process.run() } catch {
            throw T17Blocker(code: "app-launch-failed", detail: "packaged app did not launch")
        }
        return process
    }
}

extension T17Request: T17JourneyRequest {}
