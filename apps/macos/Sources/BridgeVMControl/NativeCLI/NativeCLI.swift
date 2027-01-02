import Foundation

enum NativeCLI {
    static func run(arguments: [String]) -> Int32 {
        var libraryPath = VMLibrary.root.path
        do {
            let parsed = try NativeCLIOptions.parse(arguments: arguments)
            libraryPath = parsed.libraryRoot.path
            let options = parsed.resolvingLibrarySymlinks()
            if options.showHelp {
                write(help + "\n", to: .standardOutput)
                return 0
            }
            return try execute(options)
        } catch {
            write("BridgeVM: \(message(for: error, libraryPath: libraryPath))\n", to: .standardError)
            if case NativeCLIError.invalid = error { return 2 }
            return 1
        }
    }

    /// The terminal sentence. `localizedDescription` also becomes a JSON reason, so it has no path.
    static func message(for error: Error, libraryPath: String) -> String {
        guard case NativeCLIError.unknownID(let id) = error else { return error.localizedDescription }
        return NativeLibraryConfigLoader.unknownID(id, libraryPath: libraryPath)
    }
}

enum NativeCLIError: LocalizedError {
    case invalid(String), unavailable(String), unknownID(String)
    var errorDescription: String? {
        switch self {
        case .invalid(let text), .unavailable(let text): return text
        case .unknownID(let id): return NativeLibraryConfigLoader.unknownID(id)
        }
    }
}

/// Text output turns failure codes into a sentence; --json keeps the codes. App sentences pass through,
/// and a code without its own sentence (a future one, say) still gets a readable one.
enum NativeCLIReason {
    static func sentence(_ reason: String, vmID: String, action: String, libraryPath: String = VMLibrary.root.path) -> String {
        switch reason {
        case "ownerUnavailable": return "BridgeVM isn’t open for this library. Open BridgeVM, then try again."
        case "ownerBusy": return "BridgeVM is busy with another request. Try again in a moment."
        case "timedOut": return "BridgeVM didn’t answer in time. Try again."
        case "transportFailure", "invalidEndpoint", "peerRejected", "invalidMessage":
            return "BridgeVM didn’t answer correctly. Quit and reopen BridgeVM, then try again."
        case "libraryChanged", "configurationChanged": return "The VM library changed meanwhile. Try again."
        case "deadlineExceeded":
            return "BridgeVM is still \(action) the VM. Run `bridgevm app status \(NativeCLITextValue.target(vmID, libraryPath: libraryPath))` to follow it."
        case "modelUnavailable": return "BridgeVM is still opening this library. Try again in a moment."
        case "busy": return "Another operation is using this VM. Try again when it finishes."
        case "unsupportedTarget": return "This VM isn’t waiting to be installed."
        case "targetUnavailable": return "BridgeVM isn’t installing this VM."
        case "cancellationUnavailable": return "The installation can no longer be canceled."
        case "startupFailed": return HvfRuntimeStartOutcome.didNotStart
        default:
            return reason.contains(" ") ? namingLibrary(reason, vmID: vmID, libraryPath: libraryPath)
                : "BridgeVM couldn’t finish this request. Check the VM in BridgeVM, then try again."
        }
    }

    /// The app and JSON send these sentences without a path; only terminal text names the VM and library.
    static func namingLibrary(_ reason: String, vmID: String, libraryPath: String) -> String {
        switch reason {
        case NativeLibraryConfigLoader.unknownID(vmID):
            return NativeLibraryConfigLoader.unknownID(vmID, libraryPath: libraryPath)
        case NativeRuntimeStopRefused.notOwned.reason, NativeRuntimeAppHandlers.startReplaced:
            let status = "`bridgevm app status"
            return reason.replacingOccurrences(of: status + "`",
                with: "\(status) \(NativeCLITextValue.target(vmID, libraryPath: libraryPath))`")
        default: return reason
        }
    }
}

extension NativeCLI {
    static func execute(_ options: NativeCLIOptions) throws -> Int32 {
        let root = options.libraryRoot
        func report<Value: Encodable>(_ value: Value, _ text: String, _ status: Int32) throws -> Int32 {
            try output(value, json: options.json, text: text)
            return status
        }
        func install(_ id: String, _ operation: NativeRuntimeCall.Install) throws -> Int32 {
            let result = NativeCLIInstall.run(rootURL: root, id: id, operation: operation)
            return try report(result, result.text, result.complete ? 0 : 1)
        }
        func snapshot(_ id: String, _ operation: HvfWindowsSnapshotCommand.Operation,
                      snapshotID: String? = nil, name: String? = nil) throws -> Int32 {
            let result = NativeCLISnapshot.run(rootURL: root, id: id, operation: operation, snapshotID: snapshotID, name: name)
            return try report(result, result.text, result.exitStatus)
        }
        func inventory(_ id: String?) throws -> Int32 {
            let result = try NativeLibraryReader.snapshot(rootURL: root, id: id)
            return try report(result, render(result), result.complete ? 0 : 1)
        }
        switch options.command {
        case .list: return try inventory(nil)
        case .inspect(let id): return try inventory(id)
        case .backupVerify(let folder):
            let result = NativeCLIBackupVerification.check(folder)
            return try report(result, result.text, result.exitStatus)
        case .windowsEditions(let path):
            let editions = try NativeCLICreateWindows.editions(in: path)
            guard !editions.isEmpty else { throw NativeCLIError.unavailable(NativeCLICreateWindows.unreadableEditions) }
            let text = editions.map { "\($0.index)\t\(NativeCLITextValue.escaped($0.name))\n" }.joined()
            return try report(["editions": editions], text, 0)
        case .createWindows(let request): return try executeCreateWindows(request, options)
        case .importDisk(let inputs):
            let result = NativeCLIImportDisk.run(inputs, libraryRoot: root)
            return try report(result, result.text, result.complete ? 0 : 1)
        case .install(let id): return try install(id, .install)
        case .installStatus(let id): return try install(id, .installStatus)
        case .installCancel(let id): return try install(id, .installCancel)
        case .snapshotCreate(let id, let name): return try snapshot(id, .create, name: name)
        case .snapshotLive(let id, let name):
            let result = NativeCLILiveSnapshot.run(rootURL: root, id: id, name: name)
            return try report(result, result.text(libraryPath: root.path), result.complete ? 0 : 1)
        case .snapshotRestore(let id, let snapshotID): return try snapshot(id, .restore, snapshotID: snapshotID)
        case .snapshotRename(let id, let snapshotID, let name):
            let result = NativeCLISnapshot.rename(rootURL: root, id: id, snapshotID: snapshotID, name: name)
            return try report(result, result.text, result.exitStatus)
        case .snapshotExport(let export):
            let result = NativeCLISnapshotExport.run(rootURL: root, options: export)
            return try report(result, result.text, result.exitStatus)
        case .snapshotVerify(let id, let snapshotID):
            let result = NativeCLISnapshot.verify(rootURL: root, id: id, snapshotID: snapshotID)
            return try report(result, result.text, result.exitStatus)
        case .dataDiskList(let id):
            let result = NativeCLIDataDisks.list(rootURL: root, id: id)
            return try report(result, result.text, result.exitStatus)
        case let .dataDiskExport(id, disk, folder):
            let result = NativeCLIDataDisks.export(rootURL: root, id: id, diskID: disk, to: folder)
            return try report(result, result.text, result.exitStatus)
        case .snapshotList(let id):
            let result = NativeCLISnapshotList(rootURL: root, id: id)
            return try report(result, result.text, result.complete ? 0 : 1)
        case .status(let id):
            let result = NativeCLIRuntimeStatus.snapshot(rootURL: root, id: id)
            return try report(result, result.text, result.complete ? 0 : 1)
        case .start(let id):
            let result = NativeCLIRuntimeStart.run(rootURL: root, id: id)
            return try report(result, result.text, result.started ? 0 : 1)
        case .restart(let id):
            let result = NativeCLIRuntimeRestart.run(rootURL: root, id: id)
            return try report(result, result.text, result.requested == true ? 0 : 1)
        case let .changePause(id, operation):
            let result = NativeCLIRuntimePause.run(rootURL: root, id: id, operation: operation)
            return try report(result, result.text(libraryPath: root.path), result.requested == true ? 0 : 1)
        case let .stop(id, force):
            let result = NativeCLIRuntimeStop.run(rootURL: root, id: id, force: force)
            return try report(result, result.text, result.exitStatus)
        case let .set(id, setting):
            let result = NativeCLISetPreference.run(rootURL: root, id: id, setting: setting)
            return try report(result, result.text, result.exitStatus)
        case .settings(let id):
            let result = try NativeCLISettings(rootURL: root, id: id)
            return try report(result, result.text, 0)
        case .readiness(let id):
            let result = try NativeCLIReadiness.snapshot(rootURL: root, id: id)
            return try report(result, render(result), result.launchReady ? 0 : 1)
        }
    }
}

extension NativeCLI {
    static func output<Value: Encodable>(_ value: Value, json: Bool, text: String) throws {
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            FileHandle.standardOutput.write(try encoder.encode(value))
            write("\n", to: .standardOutput)
        } else {
            write(text, to: .standardOutput)
        }
    }

    /// What JSON's `runtimeState: "unobserved"` means for list, inspect and readiness.
    static let runningStateNotChecked = "This command doesn't check whether a VM is running; use status."

    static func render(_ snapshot: NativeCLIReadiness) -> String {
        let value = NativeCLITextValue.escaped
        var lines = ["VM readiness: \(value(snapshot.id))", runningStateNotChecked,
                     "Launch prerequisites: \(snapshot.launchReady ? "ready" : "blocked")"]
        if snapshot.suspendStatePresent == true {
            lines.append("Saved memory found. Start will try to resume the VM.")
        }
        if !snapshot.engineChecksPerformed {
            lines.append("Engine prerequisite and product release checks were not evaluated.")
        }
        let diskMissing = snapshot.launchBlockers.contains { $0.code == "target-disk-missing" }
        for issue in snapshot.launchBlockers {
            // An unplugged drive hides both files. Don't advise restoring a backup yet.
            if diskMissing && issue.code == "uefi-vars-missing" {
                lines.append("The startup settings are also unavailable. Check readiness again after reconnecting the drive.")
            } else {
                lines.append("Can’t start: \(value(issue.summary))")
            }
        }
        for issue in snapshot.releaseBlockers {
            lines.append("Product release gate [\(value(issue.code))]: \(value(issue.summary))")
        }
        for observation in snapshot.recoveryObservations { lines.append("Recovery: \(value(observation))") }
        return lines.joined(separator: "\n") + "\n"
    }

    static func render(_ snapshot: NativeLibrarySnapshot) -> String {
        let value = NativeCLITextValue.escaped
        var lines = ["VM library: \(value(snapshot.libraryPath))", runningStateNotChecked]
        if snapshot.records.isEmpty { lines.append("No readable saved VMs.") }
        for record in snapshot.records {
            lines.append("\(value(record.id))\t\(NativeCLITextValue.quoted(record.displayName))\t\(value(record.backendKind))")
            if let guest = record.guestOS { lines.append("  Guest: \(value(guest.capitalized))") }
            lines.append("  Configuration: \(value(record.configPath))")
            lines.append("  Folder: \(value(record.bundlePath))")
            lines.append("  Saved resources: \(record.cpuCount.map(String.init) ?? "default") CPU, \(record.memoryMiB.map(String.init) ?? "default") MiB")
            lines.append("  Installation pending: \(record.installPending.map(String.init) ?? "unspecified")")
            for observation in record.recoveryObservations { lines.append("  Recovery: \(value(observation))") }
        }
        for issue in snapshot.issues { lines.append("Needs attention: \(value(issue.path)): \(value(issue.message))") }
        return lines.joined(separator: "\n") + "\n"
    }

    static func write(_ text: String, to handle: FileHandle) {
        handle.write(Data(text.utf8))
    }
}

/// Escape values, not the renderer's own line and column separators. JSON stays lossless.
enum NativeCLITextValue {
    /// A VM ID is only unique within its library. Keep follow-up commands on the same target,
    /// including paths with spaces, apostrophes or shell metacharacters.
    static func target(_ id: String, libraryPath: String) -> String {
        id + libraryOption(libraryPath)
    }

    static func libraryOption(_ path: String) -> String {
        guard path != VMLibrary.root.path else { return "" }
        // Keep ordinary names readable. Text escapes like a literal \n would select a
        // different directory; use bash/zsh byte escapes for unusual names instead.
        if escaped(path) != path || path.utf8.contains(0x60) {
            return " --library $'" + path.utf8.map { String(format: "\\x%02x", $0) }.joined() + "'"
        }
        return " --library '" + path.replacingOccurrences(of: "'", with: "'\\''", options: .literal) + "'"
    }

    static func escaped(_ text: String) -> String {
        var result = ""
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x08: result += "\\b"
            case 0x09: result += "\\t"
            case 0x0a: result += "\\n"
            case 0x0c: result += "\\f"
            case 0x0d: result += "\\r"
            case 0x00...0x1f, 0x7f...0x9f, 0x061c, 0x200e...0x200f,
                 0x2028...0x202e, 0x2066...0x206f:
                result += String(format: "\\u%04x", scalar.value)
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    static func quoted(_ text: String) -> String {
        guard let data = try? JSONEncoder().encode(text) else { return "\"\"" }
        // JSON already escapes quotes and C0; also neutralize C1 and bidi controls.
        return escaped(String(decoding: data, as: UTF8.self))
    }
}
