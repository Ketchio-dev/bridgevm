import Foundation
import Darwin
struct NativeCLIRuntimeStatus: Encodable {
    let schema = NativeRuntimeResponse.schema
    let scope = NativeRuntimeResponse.scope
    let vmID: String
    let libraryPath: String
    let savedConfiguration: NativeRuntimeSavedConfiguration
    let complete: Bool
    let runtimeState: String
    let unavailableReason: String?
    let appInstanceID: String?
    let observedAt: Double?
    let sessions: [NativeRuntimeSessionObservation]
    var suspendStatePresent: Bool? = nil
    var linux = false

    private enum CodingKeys: String, CodingKey {
        case schema, scope, vmID, libraryPath, savedConfiguration, complete, runtimeState
        case unavailableReason, appInstanceID, observedAt, sessions, suspendStatePresent
    }

    static func snapshot(rootURL: URL, id: String) -> Self {
        var saved = NativeRuntimeSavedConfiguration(state: .unreadable, digest: nil)
        do {
            let target = try NativeCLITarget(rootURL: rootURL, id: id)
            saved = target.saved
            let result = try target.status()
            var status = Self(vmID: id, libraryPath: target.library.identity.canonicalPath, savedConfiguration: saved,
                complete: true, runtimeState: result.sessions.contains { $0.ownership != .notObserved || $0.pendingStart == true }
                    ? "observed" : "unobserved",
                unavailableReason: nil, appInstanceID: result.appInstanceID, observedAt: result.observedAt,
                sessions: result.sessions, linux: target.config?.isLinux == true)
            if let config = target.config, config.backendKind == "hvf-engine", config.installPending != true,
               result.sessions.allSatisfy(\.inactive) {
                status.suspendStatePresent = NativeCLIReadiness.savedMemory(in: config)
            }
            return status
        } catch {
            return Self(vmID: id, libraryPath: rootURL.path, savedConfiguration: saved,
                complete: false, runtimeState: "unobserved",
                unavailableReason: NativeCLITarget.reason(error),
                appInstanceID: nil, observedAt: nil, sessions: [])
        }
    }

    /// Text names what the app reports in plain words; PIDs, run tokens and the scope stay in --json.
    var text: String {
        var lines = ["VM status: \(vmID)"]
        if let unavailableReason {
            if savedConfiguration.state == .missing {
                lines.append(NativeLibraryConfigLoader.unknownID(vmID, libraryPath: libraryPath))
            }
            lines.append(unavailableReason == "ownerUnavailable"
                ? "Status unavailable. Check that BridgeVM is open with this library."
                : NativeCLIReason.sentence(unavailableReason, vmID: vmID, action: "checking"))
        }
        if complete {
            if savedConfiguration.state == .missing { lines.append("No saved VM has this ID.") }
            if savedConfiguration.state == .unreadable { lines.append("BridgeVM couldn’t read this VM’s saved settings.") }
            if suspendStatePresent == true {
                lines.append("State: Suspended")
                lines.append("Saved memory found. Start will try to resume the VM.")
            } else if sessions.isEmpty { lines.append("BridgeVM isn’t running this VM.") }
        }
        for line in sessions.flatMap({ $0.cliLines(includeState: suspendStatePresent != true) }) {
            // As in the app's dashboard: no agent says when Linux is up.
            lines.append(linux && line == "State: Booting Windows" ? "State: Running" : HvfLinuxGuest.text(line, linux: linux))
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

extension NativeRuntimeSessionObservation {
    fileprivate var inactive: Bool {
        pendingStart != true && (ownership == .notObserved || exited)
    }

    private var exited: Bool {
        ownership == .ownedExitObserved || (ownership == .owned && ownedProcess != nil && lastOwnedExit?.process == ownedProcess)
    }

    /// The same state words as the app's VM dashboard.
    var cliLines: [String] { cliLines(includeState: true) }

    fileprivate func cliLines(includeState: Bool) -> [String] {
        let state: String
        switch connectionState {
        case _ where pendingStart == true: state = "Preparing to start"
        case _ where exited: state = "Stopped"
        case _ where driveDisconnected == true: state = "The VM’s drive was disconnected. Check the VM in BridgeVM."
        case _ where paused == true && canReportPause: state = suspending == true ? "Suspending" : "Paused"
        case _ where guestAsleep == true: state = "Linux is asleep. Open the VM display and press a key or click to wake it."
        case "connected"?: state = "Running"
        case "booting"?: state = "Booting Windows"
        case "stopping"?: state = "Shutting down"
        case "timedOut"?: state = "Needs attention. Check the VM in BridgeVM."
        default:
            switch ownership {
            case .owned: state = "Booting Windows"
            case .attachedObservation: state = "Running"
            case .ownedExitObserved, .notObserved: state = "Stopped"
            }
        }
        var lines = includeState ? ["State: \(state)"] : []
        if ownership == .attachedObservation { lines.append("  Started by another app or tool. Stop it there.") }
        if !exited, configurationMatch == .different {
            lines.append("  Its saved settings changed after it started. Restart the VM to use them.")
        }
        switch graphicsMode {
        case .basic3DOff?: lines.append("  Graphics: standard display, 3D off")
        case .experimental3D?:
            switch d3d11ForwardingAdvertised {
            case true?: lines.append("  Graphics: experimental 3D, Direct3D 11 forwarding offered to Windows")
            case false?: lines.append("  Graphics: experimental 3D, only Vulkan offered to Windows")
            case nil: lines.append("  Graphics: experimental 3D requested")
            }
        case .unverified?, nil: break
        }
        if let id = lastReportedGuestToolsID {
            lines.append("  Last reported Guest Tools ID: \(id)")
        }
        if let exit = lastOwnedExit {
            lines.append(exit.reason == "uncaughtSignal" ? "  Last run ended by signal \(exit.status)."
                         : "  Last run ended with exit status \(exit.status).")
        }
        return lines
    }
}

enum NativeCLIStatusConfiguration {
    static func read(library: NativeRuntimeLibraryHandle, id: String) -> NativeRuntimeSavedConfiguration {
        readWithConfig(library: library, id: id).0
    }

    static func readWithConfig(library: NativeRuntimeLibraryHandle, id: String) -> (NativeRuntimeSavedConfiguration, VMConfig?) {
        var entry = stat()
        if fstatat(library.descriptor, id, &entry, AT_SYMLINK_NOFOLLOW) != 0 {
            return (.init(state: errno == ENOENT ? .missing : .unreadable, digest: nil), nil)
        }
        guard entry.st_mode & S_IFMT == S_IFDIR else { return (.init(state: .unreadable, digest: nil), nil) }
        let directory = openat(library.descriptor, id, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return (.init(state: .unreadable, digest: nil), nil) }
        defer { close(directory) }
        if fstatat(directory, "vm.json", &entry, AT_SYMLINK_NOFOLLOW) != 0 {
            return (.init(state: errno == ENOENT ? .missing : .unreadable, digest: nil), nil)
        }
        do {
            let config = try NativeCLIStatusConfigReader.read(library: library, id: id)
            return (.init(state: .present, digest: try NativeRuntimeConfigurationIdentity.digest(config: config)), config)
        } catch { return (.init(state: .unreadable, digest: nil), nil) }
    }
}

/// A comparison describes one bounded, unchanged file read, never a later configuration.
enum NativeCLIStatusConfigReader {
    static func read(library: NativeRuntimeLibraryHandle, id: String) throws -> VMConfig {
        let directory = openat(library.descriptor, id, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw NativeRuntimeError.snapshotUnavailable }
        defer { close(directory) }
        let file = openat(directory, "vm.json", O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else { throw NativeRuntimeError.snapshotUnavailable }
        defer { close(file) }
        var before = stat()
        guard fstat(file, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              before.st_size >= 0, before.st_size <= VMLibrary.maximumConfigBytes else {
            throw NativeRuntimeError.snapshotUnavailable
        }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 65_536)
        while data.count <= VMLibrary.maximumConfigBytes {
            let count = Darwin.read(file, &buffer, min(buffer.count, VMLibrary.maximumConfigBytes + 1 - data.count))
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw NativeRuntimeError.snapshotUnavailable }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard data.count == before.st_size, data.count <= VMLibrary.maximumConfigBytes else {
            throw NativeRuntimeError.snapshotUnavailable
        }
        try validateUnchanged(file: file, directory: directory, library: library.descriptor, id: id, before: before)
        var config = try JSONDecoder().decode(VMConfig.self, from: data)
        config.id = id
        return config
    }

    static func validateUnchanged(file: Int32, directory: Int32, library: Int32, id: String, before: stat) throws {
        var after = stat(), registeredFile = stat(), heldDirectory = stat(), registeredDirectory = stat()
        guard fstat(file, &after) == 0, fstatat(directory, "vm.json", &registeredFile, AT_SYMLINK_NOFOLLOW) == 0,
              fstat(directory, &heldDirectory) == 0,
              fstatat(library, id, &registeredDirectory, AT_SYMLINK_NOFOLLOW) == 0,
              sameFile(before, after), sameFile(after, registeredFile),
              heldDirectory.st_dev == registeredDirectory.st_dev,
              heldDirectory.st_ino == registeredDirectory.st_ino,
              registeredDirectory.st_mode & S_IFMT == S_IFDIR else { throw NativeRuntimeError.snapshotUnavailable }
    }

    private static func sameFile(_ lhs: stat, _ rhs: stat) -> Bool {
        lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino && lhs.st_mode == rhs.st_mode
            && lhs.st_size == rhs.st_size && lhs.st_uid == rhs.st_uid
            && lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec && lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec
            && lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec && lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
    }
}
