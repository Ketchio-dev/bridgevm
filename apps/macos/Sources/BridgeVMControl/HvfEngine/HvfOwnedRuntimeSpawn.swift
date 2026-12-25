import Foundation

/// A started runner, not yet adopted by a session.
final class HvfOwnedRuntimeSpawn: @unchecked Sendable {
    let process: Process
    let channel: HvfOwnedRuntimeChannel
    let identity: HvfOwnedRuntimeIdentity
    let config: HvfEngineConfig
    private(set) var key: Data?
    /// Windows got a microphone this run (macOS allowed it at the start).
    var microphone = false

    init(process: Process, channel: HvfOwnedRuntimeChannel, config: HvfEngineConfig, key: Data?, token: UUID = UUID()) {
        self.process = process; self.channel = channel; self.config = config; self.key = key
        identity = .init(token: token, processID: process.processIdentifier)
    }

    deinit { if let count = key?.count { key?.resetBytes(in: 0..<count) } }

    static func launch(config: HvfEngineConfig, repoRoot: URL, runner: URL, key: Data?,
                       launch: (Process) throws -> Void) throws -> HvfOwnedRuntimeSpawn {
        let process = Process(); process.executableURL = runner
        let firmware = repoRoot.appendingPathComponent("firmware/edk2-aarch64-secure-code.fd")
        let fallback = repoRoot.appendingPathComponent("crates/bridgevm-hvf/firmware/edk2-aarch64-secure-code.fd")
        let arguments = config.runnerArguments(manifestPath: config.evidenceDir + "/launch-manifest.json",
            runnerPath: runner.path, firmwareCodePath: FileManager.default.fileExists(atPath: firmware.path)
                ? firmware.path : fallback.path,
            probePath: repoRoot.appendingPathComponent("target/release/examples/hvf_gic_boot_probe").path,
            agentAssetsDir: repoRoot.appendingPathComponent("scripts/win-assets").path)
        process.arguments = Array(arguments.dropFirst()); process.currentDirectoryURL = repoRoot
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("BRIDGEVM_") }
        let channel = HvfOwnedRuntimeChannel(attachedTo: process)
        try launch(process)
        let spawn = HvfOwnedRuntimeSpawn(process: process, channel: channel, config: config, key: key)
        spawn.microphone = arguments.contains("--helper-hda-microphone")
        return spawn
    }
}
